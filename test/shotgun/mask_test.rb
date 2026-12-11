require_relative "../test_helper"
require "fileutils"
require "tmpdir"
require "minitest/mock"

class Shotgun::MaskTest < Minitest::Test
  def with_repo
    Dir.mktmpdir do |dir|
      yield File.realpath(dir)
    end
  end

  def touch(repo, *rels)
    rels.each do |rel|
      FileUtils.mkdir_p(File.dirname(File.join(repo, rel)))
      File.write(File.join(repo, rel), "SECRET=1\n")
    end
  end

  def masked(result)
    result.masked.map { |e| e.dir ? "#{e.rel}/" : e.rel }
  end

  def test_defaults_cover_env_files_and_rails_keys_at_any_depth
    with_repo do |repo|
      touch(repo, ".env", ".env.local", ".env.project", "apps/web/.env.production",
            "config/master.key", "config/credentials/production.key",
            "engines/billing/config/master.key", "deploy/id_ed25519", "certs/client.p12",
            "README.md", "config/credentials/production.yml.enc", "deploy/id_ed25519.pub", ".envrc")
      assert_equal %w[.env .env.local .env.project apps/web/.env.production certs/client.p12
                      config/credentials/production.key config/master.key deploy/id_ed25519
                      engines/billing/config/master.key],
                   masked(Shotgun::Mask.resolve(repo))
    end
  end

  def test_env_templates_are_not_masked
    with_repo do |repo|
      touch(repo, ".env", ".env.example", ".env.sample", ".env.template")
      assert_equal %w[.env], masked(Shotgun::Mask.resolve(repo))
    end
  end

  # a Python virtualenv is often called .env/; defaults match files only
  def test_defaults_skip_directories
    with_repo do |repo|
      touch(repo, ".env/bin/python")
      assert_empty Shotgun::Mask.resolve(repo).masked
    end
  end

  def test_git_dir_is_never_walked
    with_repo do |repo|
      touch(repo, ".git/.env", ".git/modules/x/config/master.key")
      assert_empty Shotgun::Mask.resolve(repo).masked
    end
  end

  # A build or the user deletes files while the walk runs: an entry listed
  # but gone (or no longer reachable) by the time it is stat'ed is skipped,
  # not a crash.
  def test_entries_vanishing_mid_walk_are_skipped
    with_repo do |repo|
      touch(repo, ".env", "tmp/gone.env", "tmp/swapped/.env", "tmp/locked/.env", "tmp/kept.env")
      errors = {"gone.env" => Errno::ENOENT, "swapped" => Errno::ENOTDIR, "locked" => Errno::EACCES}
      lstat = File.method(:lstat)
      File.stub(:lstat, lambda { |path|
        error = errors[File.basename(path)]
        raise error, path if error

        lstat.call(path)
      }) do
        # (Find's own lstat fails the same way, so it doesn't descend either)
        assert_equal %w[.env tmp/kept.env], masked(Shotgun::Mask.resolve(repo, mask: ["*.env"]))
      end
    end
  end

  def test_extra_patterns_mask_files_and_directories
    with_repo do |repo|
      touch(repo, "secrets/a.txt", "keystore.jks", "lib/x.rb", ".env.example")
      result = Shotgun::Mask.resolve(repo, mask: ["secrets/", "*.jks", ".env.example"])
      assert_equal %w[.env.example keystore.jks secrets/], masked(result)
    end
  end

  # a masked directory hides everything in it, so nothing under it gets an
  # overlay of its own (podman couldn't make the mount point in a ro tmpfs)
  def test_nothing_is_masked_inside_a_masked_directory
    with_repo do |repo|
      touch(repo, "config/credentials/production.key", "config/credentials/production.yml.enc")
      File.symlink("config/credentials/production.key", File.join(repo, ".env"))
      assert_equal %w[config/credentials/], masked(Shotgun::Mask.resolve(repo, mask: ["config/credentials/"]))
    end
  end

  # a "/" anchors a pattern at the repo root; without one it matches a name
  # at any depth
  def test_anchored_and_unanchored_patterns
    with_repo do |repo|
      touch(repo, "secrets.txt", "sub/secrets.txt", "sub/deeper/token")
      assert_equal %w[secrets.txt sub/secrets.txt], masked(Shotgun::Mask.resolve(repo, mask: ["secrets.txt"]))
      assert_equal %w[sub/secrets.txt], masked(Shotgun::Mask.resolve(repo, mask: ["sub/secrets.txt"]))
      assert_equal %w[sub/deeper/token], masked(Shotgun::Mask.resolve(repo, mask: ["**/token"]))
    end
  end

  def test_unmask_exposes_a_default_match_but_not_an_explicit_mask
    with_repo do |repo|
      touch(repo, ".env", ".env.test", "keys/dev.key")
      result = Shotgun::Mask.resolve(repo, mask: ["keys/*.key"], unmask: [".env.test", "keys/dev.key"])
      assert_equal %w[.env keys/dev.key], masked(result)
      assert_equal %w[.env.test], result.exposed
    end
  end

  def test_symlink_into_the_repo_masks_its_target
    with_repo do |repo|
      touch(repo, "shared/env.real")
      File.symlink("shared/env.real", File.join(repo, ".env"))
      assert_equal %w[shared/env.real], masked(Shotgun::Mask.resolve(repo))
    end
  end

  def test_symlinked_parent_directory_masks_the_real_path
    with_repo do |repo|
      touch(repo, "shared/config/master.key")
      File.symlink("shared/config", File.join(repo, "config"))
      # the walk doesn't follow config/ (a symlinked dir), but finds the file
      # under its real name
      assert_equal %w[shared/config/master.key], masked(Shotgun::Mask.resolve(repo))
    end
  end

  def test_symlink_out_of_the_repo_is_reported_not_masked
    with_repo do |repo|
      Dir.mktmpdir do |other|
        touch(other, "env")
        File.symlink(File.join(other, "env"), File.join(repo, ".env"))
        File.symlink("missing", File.join(repo, ".env.local"))
        result = Shotgun::Mask.resolve(repo)
        assert_empty result.masked
        assert_equal %w[.env .env.local], result.outside
      end
    end
  end

  def test_validate_refuses_escaping_or_malformed_patterns
    ["/etc/passwd", "~/x", "../x", "a/../../b", ""].each do |bad|
      assert_raises(Shotgun::Error, bad) { Shotgun::Mask.validate!([bad], "mask") }
    end
    assert_raises(Shotgun::Error) { Shotgun::Mask.validate!("x", "mask") }
    assert_raises(Shotgun::Error) { Shotgun::Mask.validate!([1], "mask") }
    assert_equal %w[secrets/ *.jks], Shotgun::Mask.validate!(%w[secrets/ *.jks], "mask")
  end

  def test_args_bind_the_empty_file_or_a_read_only_tmpfs
    entries = [Shotgun::Mask::Entry.new(rel: ".env", dir: false),
               Shotgun::Mask::Entry.new(rel: "secrets", dir: true)]
    assert_equal ["-v", "/e:/workspace/.env:ro,z",
                  "--mount", "type=tmpfs,destination=/workspace/secrets,ro=true,tmpfs-mode=0555,tmpfs-size=4k,notmpcopyup"],
                 Shotgun::Mask.args(entries, root: "/workspace", source: "/e")
    assert_equal ["-v", "/e:/host/.env:ro,z"], Shotgun::Mask.args(entries.first(1), root: "/host", source: "/e")
  end

  # a mask that can't be expressed must refuse, never be dropped silently
  def test_args_refuse_paths_podman_cannot_express
    ["a:b.key", "a,b.key"].each do |rel|
      error = assert_raises(Shotgun::Error) do
        Shotgun::Mask.args([Shotgun::Mask::Entry.new(rel: rel, dir: false)], root: "/workspace", source: "/e")
      end
      assert_match(/can't mask/, error.message)
    end
  end

  def test_summary_lines_name_masked_exposed_and_outside_paths
    result = Shotgun::Mask::Result.new(masked: [Shotgun::Mask::Entry.new(rel: ".env", dir: false),
                                                Shotgun::Mask::Entry.new(rel: "secrets", dir: true)],
                                       exposed: [".env.test"], outside: [".env.local"])
    assert_equal ["masked (empty, read-only): .env", "masked (empty, read-only): secrets/",
                  "not masked (unmask): .env.test",
                  "not masked: .env.local (symlink out of the repo; its target is not mounted)"],
                 Shotgun::Mask.summary_lines(result)
  end

  # Claude Code applies a settings file's env to itself and its tools, so the
  # repo's uncommitted one is a secret file; Claude also saves choices in it,
  # so its overlay is writable
  def test_claude_local_settings_get_a_writable_overlay_at_any_depth
    with_repo do |repo|
      touch(repo, ".claude/settings.local.json", "apps/web/.claude/settings.local.json",
            ".claude/settings.json", "settings.local.json", ".env")
      result = Shotgun::Mask.resolve(repo)
      assert_equal %w[.claude/settings.local.json .env apps/web/.claude/settings.local.json], masked(result)
      assert_equal %w[.claude/settings.local.json apps/web/.claude/settings.local.json],
                   result.masked.select(&:writable).map(&:rel)
    end
  end

  def test_claude_local_settings_honor_unmask_and_an_explicit_mask
    with_repo do |repo|
      touch(repo, ".claude/settings.local.json")
      exposed = Shotgun::Mask.resolve(repo, unmask: ["**/.claude/settings.local.json"])
      assert_empty exposed.masked
      assert_equal %w[.claude/settings.local.json], exposed.exposed
      explicit = Shotgun::Mask.resolve(repo, mask: [".claude/settings.local.json"])
      assert_equal [false], explicit.masked.map(&:writable)
    end
  end

  # Find doesn't follow a symlinked .claude/, and the file's real name need
  # not match the pattern
  def test_claude_local_settings_behind_a_symlinked_claude_dir_are_masked
    with_repo do |repo|
      touch(repo, "agent-config/settings.local.json")
      File.symlink("agent-config", File.join(repo, ".claude"))
      assert_equal %w[agent-config/settings.local.json], masked(Shotgun::Mask.resolve(repo))
      assert_equal %w[.claude/settings.local.json],
                   Shotgun::Mask.resolve(repo, unmask: [".claude/settings.local.json"]).exposed
      assert_equal %w[agent-config/], masked(Shotgun::Mask.resolve(repo, mask: [".claude/"])), "an explicit mask still covers the dir"
    end
  end

  # one file, two reasons: read-only wins, whichever the walk meets first
  def test_a_secret_linked_as_claude_settings_stays_read_only
    with_repo do |repo|
      touch(repo, ".env", "a/.keep")
      FileUtils.mkdir_p(File.join(repo, ".claude"))
      File.symlink("../.env", File.join(repo, ".claude", "settings.local.json"))
      result = Shotgun::Mask.resolve(repo)
      assert_equal [[".env", false]], result.masked.map { |e| [e.rel, e.writable] }
    end
  end

  def test_args_bind_a_writable_entry_to_its_own_session_file
    entries = %w[.claude/settings.local.json web/.claude/settings.local.json].map do |rel|
      Shotgun::Mask::Entry.new(rel: rel, dir: false, writable: true)
    end
    assert_raises(Shotgun::Error) { Shotgun::Mask.args(entries, root: "/workspace", source: "/e") }
    files = Shotgun::Mask.place_overlays(entries, "/s")
    assert_equal 2, files.size
    assert_equal ["{}\n"], files.values.uniq
    one, two = files.keys
    assert_equal ["-v", "/s/#{one}:/workspace/.claude/settings.local.json:z",
                  "-v", "/s/#{two}:/workspace/web/.claude/settings.local.json:z"],
                 Shotgun::Mask.args(entries, root: "/workspace", source: nil)
  end

  def test_summary_says_a_writable_overlay_is_not_read_only
    result = Shotgun::Mask::Result.new(masked: [Shotgun::Mask::Entry.new(rel: ".claude/settings.local.json", dir: false, writable: true)],
                                       exposed: [], outside: [])
    assert_equal ["masked (as {}, writable, this session only): .claude/settings.local.json"],
                 Shotgun::Mask.summary_lines(result)
  end
end
