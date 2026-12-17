require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "shellwords"

module Shotgun
  # Secret masking as the CLI shows it: the pre-launch summary and the
  # SHOTGUN_NO_LAUNCH argv.
  class CliMaskTest < Minitest::Test
    def test_dry_run_lists_masked_secrets_and_their_overlays
      Dir.mktmpdir do |tmp|
        tmp = File.realpath(tmp)
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(File.join(repo, "config", "credentials"))
        File.write(File.join(repo, ".env"), "KEY=1\n")
        File.write(File.join(repo, ".env.example"), "KEY=\n")
        File.write(File.join(repo, "config", "credentials", "production.key"), "k\n")
        home = File.join(tmp, "home")
        out, err, status = Open3.capture3(env(home), exe, "run", repo, "--", "true")
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true), "masked (empty, read-only): .env"
        assert_includes out.lines(chomp: true), "masked (empty, read-only): config/credentials/production.key"
        refute_match(/\.env\.example/, out)
        empty = File.join(home, ".cache", "shotgun", "empty")
        assert_match(%r{ -v #{Regexp.escape(empty)}:/workspace/\.env:ro,z }, err)
        assert_match(%r{ -v #{Regexp.escape(empty)}:/workspace/config/credentials/production\.key:ro,z }, err)
      end
    end

    # in every profile and under /host in git mode: a writable file of the
    # session's own, never the repo's and never the shared read-only one
    def test_claude_local_settings_get_a_session_overlay
      {"repo" => [], "compose" => [], "git" => ["--git"]}.each do |mode, flags|
        Dir.mktmpdir do |tmp|
          tmp = File.realpath(tmp)
          repo = File.join(tmp, "repo")
          home = File.join(tmp, "home")
          FileUtils.mkdir_p(File.join(repo, ".claude"))
          system("git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "init", "-q", repo, exception: true)
          system("git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "i", exception: true)
          File.write(File.join(repo, ".claude", "settings.local.json"), %({"env":{"LEAK_CANARY":"x"}}))
          File.write(File.join(repo, "compose.yml"), "services: {}\n") if mode == "compose"
          out, err, status = Open3.capture3(env(home), exe, "--yolo", *flags, "--session-id", "m-1", repo, "--", "true")
          assert_equal 0, status.exitstatus, err
          assert_includes out.lines(chomp: true), "masked (as {}, writable, this session only): .claude/settings.local.json"
          root = mode == "git" ? "/host" : "/workspace"
          dir = Regexp.escape("#{home}/.local/state/shotgun/session-files/m-1")
          assert_match(%r{ -v #{dir}/mask-[0-9a-f]{16}\.json:#{root}/\.claude/settings\.local\.json:z }, err)
          refute File.exist?(File.join(home, ".local")), "a dry run creates no session files"
          refute File.exist?(File.join(home, ".cache")), "the shared empty file isn't needed"
        end
      end
    end

    def test_dry_run_names_a_symlink_out_of_the_repo
      Dir.mktmpdir do |tmp|
        tmp = File.realpath(tmp)
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(repo)
        File.write(File.join(tmp, "real.env"), "KEY=1\n")
        File.symlink(File.join(tmp, "real.env"), File.join(repo, ".env"))
        out, err, status = Open3.capture3(env(File.join(tmp, "home")), exe, "run", repo, "--", "true")
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true),
                        "not masked: .env (symlink out of the repo; its target is not mounted)"
        refute_match(/\.env:ro/, err)
      end
    end

    # masking narrows the sandbox: a `mask` key launches without a prompt
    def test_extra_mask_patterns_need_no_approval
      Dir.mktmpdir do |tmp|
        tmp = File.realpath(tmp)
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(File.join(repo, "secrets"))
        File.write(File.join(repo, "secrets", "token"), "t\n")
        File.write(File.join(repo, ".pi-sandbox"), %(mask = ["secrets/"]\n))
        out, err, status = Open3.capture3(env(File.join(tmp, "home")), exe, "--headless", repo, "true")
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true), "masked (empty, read-only): secrets/"
        # the dry run shell-quotes argv (Shellwords escapes "=")
        mount = "type=tmpfs,destination=/workspace/secrets,ro=true,tmpfs-mode=0555,tmpfs-size=4k,notmpcopyup"
        assert_includes err, " --mount #{Shellwords.escape(mount)} "
      end
    end

    # exposing a secret is a grant: it asks, headless aborts with 75, and
    # only an approval (here --yolo) launches without the overlay
    def test_unmask_needs_approval_and_headless_never_grants_it
      Dir.mktmpdir do |tmp|
        tmp = File.realpath(tmp)
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(repo)
        File.write(File.join(repo, ".env"), "KEY=1\n")
        File.write(File.join(repo, ".env.test"), "KEY=test\n")
        File.write(File.join(repo, ".pi-sandbox"), %(unmask = [".env.test"]\n))
        home = File.join(tmp, "home")

        out, err, status = Open3.capture3(env(home), exe, "--headless", repo, "true")
        assert_equal 75, status.exitstatus, out + err
        assert_includes err, "expose masked secrets: .env.test"
        assert_includes err, "exposed now: .env.test"
        assert_match(/"reason":"request_not_approved"/, err)
        refute_match(/would run/, err)

        _out, err, status = Open3.capture3(env(home), exe, repo, "true", stdin_data: "")
        assert_equal 2, status.exitstatus, err
        assert_match(/no terminal to ask on/, err)

        out, err, status = Open3.capture3(env(home), exe, "--yolo", repo, "true")
        assert_equal 0, status.exitstatus, err
        lines = out.lines(chomp: true)
        assert_includes lines, "masked (empty, read-only): .env"
        assert_includes lines, "not masked (unmask): .env.test"
        refute_match(/\.env\.test:ro/, err)
      end
    end

    private

    def env(home)
      {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => home}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
