require_relative "../test_helper"
require "fileutils"
require "tmpdir"

class Shotgun::ScaffoldTest < Minitest::Test
  REL = Shotgun::Scaffold::DEFAULT_REL_PATH
  CONTAINER = File.expand_path("../../container", __dir__)

  # --- the template ----------------------------------------------------------

  def test_template_passes_the_image_contract
    report = Shotgun::Images.validate_contract(Shotgun::Scaffold::TEMPLATE, path: REL)
    assert_equal Shotgun::Images::USER, report[:user]
    assert_equal Shotgun::Images::WORKDIR, report[:workdir]
    # exec form, the only one the check accepts
    assert_equal "[\"#{Shotgun::Images::ENTRYPOINT}\"]", report[:entrypoint]
  end

  def test_template_installs_openssh_keygen_like_the_default_image
    assert_match(/apk add --no-cache.*?\bopenssh-keygen\b/m, Shotgun::Scaffold::TEMPLATE)
    assert_match(/apk add --no-cache.*?\bopenssh-keygen\b/m, File.read(File.join(CONTAINER, "Containerfile")))
  end

  def test_template_is_frozen_and_reproducible
    assert_predicate Shotgun::Scaffold::TEMPLATE, :frozen?
    assert_equal Shotgun::Scaffold::TEMPLATE, Shotgun::Scaffold::TEMPLATE.dup
  end

  def test_template_marks_the_customization_sections
    text = Shotgun::Scaffold::TEMPLATE
    assert_match(/customize: apk packages/, text)
    assert_match(/customize: npm packages/, text)
    assert_match(/customize: your app's stack/, text)
    assert_match(/customize: other agents/, text)
    # contract values come from Images' constants — the single source — never
    # duplicated literals
    assert_includes text, "addgroup -g #{Shotgun::Images::GID} #{Shotgun::Images::USER}"
    assert_includes text, "adduser -D -u #{Shotgun::Images::UID}"
    assert_includes text, "USER #{Shotgun::Images::USER}"
    assert_includes text, "WORKDIR #{Shotgun::Images::WORKDIR}"
    assert_includes text, "ENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]"
    # dev's shell is bash, as in the default image: Codex runs its tool
    # commands in it, and only bash reads the launcher's BASH_ENV (Limits)
    assert_match(/adduser [^\n]*-s \/bin\/bash /, text)
  end

  # The other-agents hint is commented out (the scaffold builds pi only) and
  # pins the same versions the default image installs.
  def test_template_hints_the_default_image_s_pinned_agents
    recipe = File.read(File.join(CONTAINER, "Containerfile"))
    claude = recipe[/^ARG CLAUDE_CODE_VERSION=(\S+)$/, 1]
    codex = recipe[/^ARG CODEX_VERSION=(\S+)$/, 1]
    hint = Shotgun::Scaffold::TEMPLATE.lines.grep(/claude-code@/).first
    assert_match(/\A# RUN npm install .*@anthropic-ai\/claude-code@#{Regexp.escape(claude)} @openai\/codex@#{Regexp.escape(codex)} /, hint)
    refute(Shotgun::Images.instructions(Shotgun::Scaffold::TEMPLATE).any? { |i| i.include?("claude-code") },
           "the hint must stay a comment")
  end

  # The embedded RUN blobs decode to the default image's companion files byte
  # for byte: the scaffold preserves the default recipe's behavior without the
  # repo needing (or the template referencing) a container/ directory.
  def test_embedded_blobs_are_the_default_image_s_companion_files
    written = embedded_files(Shotgun::Scaffold::TEMPLATE)
    # compared as bytes (the blobs decode as ASCII-8BIT; the files are UTF-8)
    assert_equal File.read(File.join(CONTAINER, "storage.conf")).b,
                 written.fetch("/home/dev/.config/containers/storage.conf").b
    assert_equal File.read(File.join(CONTAINER, "containers.conf")).b,
                 written.fetch("/home/dev/.config/containers/containers.conf").b
    assert_equal File.read(File.join(CONTAINER, "entrypoint.sh")).b,
                 written.fetch("/usr/local/bin/shotgun-entrypoint").b
    assert_equal File.read(File.join(CONTAINER, "healthchecks.sh")).b,
                 written.fetch("/usr/local/bin/shotgun-healthchecks").b
  end

  # --- Scaffold.run ----------------------------------------------------------

  def test_run_creates_the_file_dev_writable_and_updates_an_existing_config
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      File.write(File.join(repo, ".pi-sandbox"),
                 "profile = \"repo\"\npaths = [\"vendor\"]\ngit = true\n# keep me\n")

      assert_equal REL, Shotgun::Scaffold.run(repo)

      assert_equal Shotgun::Scaffold::TEMPLATE, File.read(File.join(repo, REL))
      assert_equal 0o644, File.stat(File.join(repo, REL)).mode & 0o777, "the file is dev-writable"
      config = File.read(File.join(repo, ".pi-sandbox"))
      assert_includes config, "containerfile = \"#{REL}\""
      assert_includes config, "profile = \"repo\""
      assert_includes config, "paths = [\"vendor\"]"
      assert_includes config, "git = true"
      assert_includes config, "# keep me"
      parsed = Shotgun::Override.load(repo)
      assert_equal REL, parsed.containerfile
      assert_equal "repo", parsed.profile
      assert_equal true, parsed.git
      assert_equal ["vendor"], parsed.paths
    end
  end

  def test_run_without_a_config_creates_one_with_only_the_containerfile_line
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)

      Shotgun::Scaffold.run(repo)

      assert_equal "containerfile = \"#{REL}\"\n", File.read(File.join(repo, ".pi-sandbox"))
    end
  end

  def test_run_creates_missing_parent_directories
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)

      Shotgun::Scaffold.run(repo, rel_path: "images/nested/dev.Containerfile")

      assert File.file?(File.join(repo, "images", "nested", "dev.Containerfile"))
      assert_includes File.read(File.join(repo, ".pi-sandbox")),
                      "containerfile = \"images/nested/dev.Containerfile\""
    end
  end

  def test_run_refuses_an_existing_target_and_changes_nothing
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      config = "profile = \"repo\"\n"
      File.write(File.join(repo, ".pi-sandbox"), config)
      FileUtils.mkdir_p(File.join(repo, "sandbox"))
      File.write(File.join(repo, REL), "FROM scratch\n")

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/already exists/, error.message)
      assert_equal "FROM scratch\n", File.read(File.join(repo, REL)), "the target is never overwritten"
      assert_equal config, File.read(File.join(repo, ".pi-sandbox")), "the config is untouched"
      refute_includes File.read(File.join(repo, ".pi-sandbox")), "containerfile"
    end
  end

  def test_run_refuses_a_dangling_symlink_target
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      FileUtils.mkdir_p(File.join(repo, "sandbox"))
      File.symlink("nowhere", File.join(repo, REL))

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/already exists/, error.message)
      refute File.exist?(File.join(repo, "nowhere"))
    end
  end

  # The config write would clobber a Containerfile written to the config's own
  # path (and leave TOML where a recipe belongs), so every spelling of that path
  # is refused before anything is written.
  CONFIG_ALIASES = [".pi-sandbox", "sandbox/../.pi-sandbox", "./.pi-sandbox"].freeze

  def test_run_refuses_a_target_that_is_the_config_file_and_writes_nothing
    CONFIG_ALIASES.each do |rel|
      Dir.mktmpdir do |tmp|
        repo = repo_in(tmp)
        error = assert_raises(Shotgun::Error, rel) { Shotgun::Scaffold.run(repo, rel_path: rel) }
        assert_match(/config/, error.message, rel)
        assert_includes error.message, ".pi-sandbox", rel
        assert_empty Dir.children(repo), "nothing created for #{rel}"
      end
    end
  end

  def test_run_refuses_a_target_that_is_the_config_file_and_keeps_its_bytes
    CONFIG_ALIASES.each do |rel|
      Dir.mktmpdir do |tmp|
        repo = repo_in(tmp)
        config = "profile = \"repo\"\n# keep me\n"
        File.write(File.join(repo, ".pi-sandbox"), config)
        error = assert_raises(Shotgun::Error, rel) { Shotgun::Scaffold.run(repo, rel_path: rel) }
        assert_match(/config/, error.message, rel)
        assert_equal config, File.read(File.join(repo, ".pi-sandbox")), rel
        assert_equal [".pi-sandbox"], Dir.children(repo), "nothing else created for #{rel}"
      end
    end
  end

  def test_run_refuses_a_target_that_is_a_symlink_to_the_config_file
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      config = "profile = \"repo\"\n"
      File.write(File.join(repo, ".pi-sandbox"), config)
      File.symlink(".pi-sandbox", File.join(repo, "alias"))
      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo, rel_path: "alias") }
      assert_includes error.message, ".pi-sandbox"
      assert_equal config, File.read(File.join(repo, ".pi-sandbox"))
    end
  end

  def test_run_refuses_an_image_key_and_writes_nothing
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      config = "image = \"quay.io/me/rust-dev:latest\"\n"
      File.write(File.join(repo, ".pi-sandbox"), config)

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/image is already set/, error.message)
      assert_match(/mutually exclusive/, error.message)
      refute File.exist?(File.join(repo, REL)), "no target is created on a conflicting config"
      refute File.exist?(File.join(repo, "sandbox"))
      assert_equal config, File.read(File.join(repo, ".pi-sandbox"))
    end
  end

  def test_run_refuses_an_existing_containerfile_key
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      File.write(File.join(repo, ".pi-sandbox"), "containerfile = \"other/Containerfile\"\n")

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/containerfile is already set/, error.message)
      refute File.exist?(File.join(repo, REL))
    end
  end

  # Override.load reads an empty string as unset — but leaving the line in
  # place and appending would make a TOML duplicate key that breaks the next
  # load. Only that line is rewritten; its comment (and everything else) stays.
  def test_run_replaces_an_empty_image_line_and_keeps_its_comment
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      File.write(File.join(repo, ".pi-sandbox"), "image = \"\" # not using images\nprofile = \"repo\"\n")

      Shotgun::Scaffold.run(repo)

      config = File.read(File.join(repo, ".pi-sandbox"))
      assert_includes config, "# not using images"
      assert_includes config, "profile = \"repo\""
      assert_includes config, "containerfile = \"#{REL}\""
      refute_match(/^image\s*=/, config)
      parsed = Shotgun::Override.load(repo)
      assert_nil parsed.image
      assert_equal REL, parsed.containerfile
    end
  end

  def test_run_replaces_an_empty_containerfile_line_instead_of_duplicating_it
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      File.write(File.join(repo, ".pi-sandbox"), "containerfile = \"\"\n")

      Shotgun::Scaffold.run(repo)

      config = File.read(File.join(repo, ".pi-sandbox"))
      assert_equal 1, containerfile_key_lines(config), "no TOML duplicate key"
      assert_equal REL, Shotgun::Override.load(repo).containerfile
    end
  end

  # TOML spells the same key several ways, and Override.load reads every empty
  # one as unset — quoted key names, literal ('') and single-line multi-line
  # ("""""" / '''''') empty strings. A line edit that only recognizes
  # `containerfile = ""` appends a second containerfile key onto those, and a
  # TOML duplicate key makes the next load fail: the repo ends up with a
  # scaffolded Containerfile and a corrupted config. So every empty spelling
  # that is one line long is rewritten in place, keeping its own key style.
  def test_run_rewrites_every_single_line_empty_containerfile_spelling
    forms = [
      "containerfile = \"\"\n",
      "\"containerfile\" = \"\"\n",
      "'containerfile' = ''\n",
      "containerfile = \"\"\"\"\"\"\n",
      "containerfile = ''''''\n",
      "  \"containerfile\"   =   \"\"   # keep me\n",
      "\"image\" = \"\"\ncontainerfile = \"\"\n"
    ]
    forms.each do |config|
      Dir.mktmpdir do |tmp|
        repo = repo_in(tmp)
        File.write(File.join(repo, ".pi-sandbox"), "#{config}profile = \"repo\"\n")

        assert_equal REL, Shotgun::Scaffold.run(repo), config

        written = File.read(File.join(repo, ".pi-sandbox"))
        assert_equal 1, containerfile_key_lines(written), "one containerfile key for #{config.inspect}"
        assert_includes written, "profile = \"repo\"", config.inspect
        assert_equal REL, Shotgun::Override.load(repo).containerfile, config.inspect
        assert_nil Shotgun::Override.load(repo).image, config.inspect
      end
    end
  end

  # The manager's repro, spelled out: the quoted key has to keep working for
  # the *real* config shapes — comment preserved, profile preserved, and the
  # generated file still loadable by Override (which rejects duplicate keys).
  def test_run_replaces_a_quoted_empty_containerfile_key_and_keeps_the_config_loadable
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      File.write(File.join(repo, ".pi-sandbox"),
                 "\"containerfile\" = \"\" # placeholder\nprofile = \"repo\"\ngit = true\n")

      Shotgun::Scaffold.run(repo)

      config = File.read(File.join(repo, ".pi-sandbox"))
      assert_includes config, "# placeholder", "the comment survives"
      assert_includes config, "profile = \"repo\""
      assert_includes config, "git = true"
      parsed = Shotgun::Override.load(repo)
      assert_equal REL, parsed.containerfile
      assert_equal "repo", parsed.profile
      assert_equal true, parsed.git
      assert File.file?(File.join(repo, REL))
    end
  end

  # Same for `image`: a quoted or multi-line-spelled empty image line is still
  # an unset key, and leaving it while appending containerfile would be a
  # duplicate — so it is dropped (comment kept) like the bare form.
  def test_run_drops_quoted_and_multiline_empty_image_lines
    ["\"image\" = \"\" # not using images\n", "'image' = ''\n", "image = \"\"\"\"\"\"\n"].each do |line|
      Dir.mktmpdir do |tmp|
        repo = repo_in(tmp)
        File.write(File.join(repo, ".pi-sandbox"), "#{line}profile = \"repo\"\n")

        Shotgun::Scaffold.run(repo)

        config = File.read(File.join(repo, ".pi-sandbox"))
        assert_equal 0, image_key_lines(config), "image key dropped from #{line.inspect}"
        assert_includes config, "profile = \"repo\""
        assert_includes config, "containerfile = \"#{REL}\"", line.inspect
        parsed = Shotgun::Override.load(repo)
        assert_nil parsed.image, line.inspect
        assert_equal REL, parsed.containerfile, line.inspect
      end
    end
  end

  # A value that spans lines (`containerfile = """\n"""`) is empty as far as
  # Override.load is concerned but is not one line, so the line editor cannot
  # rewrite it and appending would duplicate the key. Rather than corrupt the
  # config, scaffold refuses to write anything: the generated text is parsed
  # and checked before the first file hits disk.
  def test_run_refuses_a_multiline_empty_containerfile_value_and_creates_nothing
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      config = "containerfile = \"\"\"\n\"\"\"\nprofile = \"repo\"\n"
      File.write(File.join(repo, ".pi-sandbox"), config)

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/scaffold can.t rewrite it safely/, error.message)
      assert_match(/containerfile/, error.message)
      refute File.exist?(File.join(repo, REL)), "no Containerfile behind a refused config edit"
      refute File.exist?(File.join(repo, "sandbox")), "no directory either"
      assert_equal config, File.read(File.join(repo, ".pi-sandbox")), "the config is untouched"
    end
  end

  # The parse check is not only about duplicate keys: rewriting a key-looking
  # line that lives inside a multi-line string value would silently change
  # another key (paths here) while still setting containerfile correctly. The
  # generated config is compared against the original key by key, so any such
  # edit is refused instead of written.
  def test_run_refuses_an_edit_that_would_perturb_another_key
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      config = "profile = \"repo\"\npaths = [\"\"\"\nimage = \"\"\n\"\"\"]\n"
      File.write(File.join(repo, ".pi-sandbox"), config)

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/scaffold can.t rewrite it safely/, error.message)
      assert_match(/paths/, error.message)
      refute File.exist?(File.join(repo, REL))
      refute File.exist?(File.join(repo, "sandbox"))
      assert_equal config, File.read(File.join(repo, ".pi-sandbox"))
    end
  end

  def test_run_quotes_custom_paths_safely_for_toml
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      rel = 'we"ird dir\Contract file'

      Shotgun::Scaffold.run(repo, rel_path: rel)

      assert File.file?(File.join(repo, rel))
      assert_equal rel, Shotgun::Override.load(repo).containerfile,
                   "the quoted path round-trips through Override.load"
    end
  end

  def test_run_refuses_paths_that_leave_the_repo
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = repo_in(tmp)

      ["../outside", "a/../../outside"].each do |rel|
        error = assert_raises(Shotgun::Error, rel) { Shotgun::Scaffold.run(repo, rel_path: rel) }
        assert_match(/must live inside the repo/, error.message, rel)
      end
      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo, rel_path: "/etc/passwd") }
      assert_match(/repo-relative/, error.message)
      refute File.exist?(File.join(tmp, "outside")), "nothing is written outside the repo"
      Dir[File.join(repo, "**/*")].each { |p| refute File.file?(p), "#{p} created for #{rel}" }
    end
  end

  def test_run_refuses_a_symlinked_parent_that_leaves_the_repo
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = repo_in(tmp)
      FileUtils.mkdir_p(File.join(tmp, "outside"))
      File.symlink(File.join(tmp, "outside"), File.join(repo, "sandbox"))

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/must live inside the repo/, error.message)
      refute File.exist?(File.join(tmp, "outside", "Containerfile")), "no write through the escaping symlink"
    end
  end

  def test_run_allows_a_symlinked_parent_that_stays_inside_the_repo
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      FileUtils.mkdir_p(File.join(repo, "other"))
      File.symlink("other", File.join(repo, "docs"))

      Shotgun::Scaffold.run(repo, rel_path: "docs/Containerfile")

      assert File.file?(File.join(repo, "other", "Containerfile"))
      assert_equal "docs/Containerfile", Shotgun::Override.load(repo).containerfile
    end
  end

  def test_run_refuses_a_config_symlink_out_of_the_repo
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = repo_in(tmp)
      outside = File.join(tmp, "elsewhere.pi-sandbox")
      File.write(outside, "profile = \"repo\"\n")
      File.symlink(outside, File.join(repo, ".pi-sandbox"))

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/must live inside the repo/, error.message)
      assert_equal "profile = \"repo\"\n", File.read(outside), "the outside config is untouched"
      refute File.exist?(File.join(repo, REL))
    end
  end

  def test_run_refuses_a_malformed_config_and_creates_nothing
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      File.write(File.join(repo, ".pi-sandbox"), "profile = [\n")

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/malformed TOML/, error.message)
      refute File.exist?(File.join(repo, REL)), "no target before the config is valid"
      refute File.exist?(File.join(repo, "sandbox"))
    end
  end

  def test_run_refuses_a_config_symlink_that_stays_inside_the_repo
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      File.write(File.join(repo, "real.toml"), "profile = \"repo\"\n")
      File.symlink("real.toml", File.join(repo, ".pi-sandbox"))

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo) }
      assert_match(/\.pi-sandbox: is a symlink/, error.message)
      assert File.symlink?(File.join(repo, ".pi-sandbox")), "the link is left alone"
      assert_equal "profile = \"repo\"\n", File.read(File.join(repo, "real.toml"))
      refute File.exist?(File.join(repo, "sandbox"))
    end
  end

  # --- write-time races ------------------------------------------------------
  #
  # An agent in an already-running sandbox can rewrite the repo between
  # scaffold's checks and its writes. The `hook:` seam runs at each write
  # boundary so these swaps land deterministically, exactly where the race
  # window is.

  SENTINEL = "DO NOT OVERWRITE\n"

  def test_run_never_writes_through_a_config_swapped_for_an_outside_symlink
    Dir.mktmpdir do |tmp|
      Dir.mktmpdir do |elsewhere|
        repo = repo_in(tmp)
        config = File.join(repo, ".pi-sandbox")
        File.write(config, "profile = \"repo\"\n")
        sentinel = File.join(elsewhere, "credentials")
        File.write(sentinel, SENTINEL)
        swap = lambda do |stage|
          next unless stage == :replace_config

          File.unlink(config)
          File.symlink(sentinel, config)
        end

        begin
          Shotgun::Scaffold.run(repo, hook: swap)
        rescue Shotgun::Error
          nil # failing cleanly is fine too; writing outside is not
        end

        assert_equal SENTINEL, File.binread(sentinel), "the outside file is untouched"
        refute File.symlink?(config), "the swapped-in link is replaced, never followed"
        assert_equal "profile = \"repo\"\ncontainerfile = \"#{REL}\"\n", File.read(config)
      end
    end
  end

  def test_run_never_overwrites_a_target_created_after_the_existence_check
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      config = File.join(repo, ".pi-sandbox")
      File.write(config, "profile = \"repo\"\n")
      target = File.join(repo, REL)
      plant = ->(stage) { File.write(target, "FROM competing\n") if stage == :create_target }

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo, hook: plant) }
      assert_match(/#{Regexp.escape(REL)}: .*already exists/, error.message)
      assert_equal "FROM competing\n", File.read(target), "the competing file is never overwritten"
      assert_equal "profile = \"repo\"\n", File.read(config), "the config is untouched"
    end
  end

  def test_run_never_follows_a_target_symlink_planted_after_the_existence_check
    Dir.mktmpdir do |tmp|
      Dir.mktmpdir do |elsewhere|
        repo = repo_in(tmp)
        sentinel = File.join(elsewhere, "credentials")
        File.write(sentinel, SENTINEL)
        target = File.join(repo, REL)
        plant = ->(stage) { File.symlink(sentinel, target) if stage == :create_target }

        error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo, hook: plant) }
        assert_match(/already exists/, error.message)
        assert_equal SENTINEL, File.binread(sentinel), "the outside file is untouched"
        assert File.symlink?(target), "the planted link is left alone"
        refute File.exist?(File.join(repo, ".pi-sandbox")), "no config for a failed scaffold"
      end
    end
  end

  def test_run_never_writes_through_a_parent_directory_swapped_for_an_outside_symlink
    Dir.mktmpdir do |tmp|
      Dir.mktmpdir do |elsewhere|
        repo = repo_in(tmp)
        parent = File.join(repo, "sandbox")
        FileUtils.mkdir_p(parent)
        swap = lambda do |stage|
          next unless stage == :create_target

          File.rename(parent, File.join(repo, "sandbox.moved"))
          File.symlink(elsewhere, parent)
        end

        begin
          Shotgun::Scaffold.run(repo, hook: swap)
        rescue Shotgun::Error
          nil # failing cleanly is fine too; writing outside is not
        end

        assert_empty Dir.children(elsewhere), "nothing is created outside the repo"
      end
    end
  end

  def test_a_failed_config_write_keeps_the_original_bytes_and_leaves_no_temp_file
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      original = "profile = \"repo\"   # spacing kept\n"
      File.write(File.join(repo, ".pi-sandbox"), original)
      fail_at_replace = ->(stage) { raise Errno::ENOSPC if stage == :replace_config }

      error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run(repo, hook: fail_at_replace) }
      assert_match(/scaffold failed/, error.message)
      assert_equal original, File.binread(File.join(repo, ".pi-sandbox"))
      assert_equal [".pi-sandbox"], Dir.children(repo), "no temp file, no half-scaffold"
    end
  end

  def test_missing_repo_is_reported_descriptively
    error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run("/nonexistent/scaffold-repo") }
    assert_match(/repo directory not found/, error.message)
    assert_match(/\/nonexistent\/scaffold-repo/, error.message)
  end

  private

  # Key lines in any single-line spelling TOML allows for them, so a test can
  # assert "exactly one containerfile key" the way TomlRB counts it — a bare
  # `\Acontainerfile\s*=` check would miss `"containerfile" = ...` and let a
  # duplicate key through.
  def containerfile_key_lines(config)
    config.lines.count { |line| line =~ /\A\s*("containerfile"|'containerfile'|containerfile)\s*=/ }
  end

  def image_key_lines(config)
    config.lines.count { |line| line =~ /\A\s*("image"|'image'|image)\s*=/ }
  end

  # @param tmp [String] a tmpdir
  # @return [String] a fresh, real-pathed empty repo directory inside it
  def repo_in(tmp)
    FileUtils.mkdir_p(File.join(tmp, "repo"))
    File.join(File.realpath(tmp), "repo")
  end

  # @param text [String] a Containerfile
  # @return [Hash{String => String}] embedded-file path → decoded bytes
  def embedded_files(text)
    text.scan(/echo '([A-Za-z0-9+\/=]+)' \| base64 -d > (\S+)/)
        .to_h { |(blob, path)| [path, blob.unpack1("m")] }
  end
end
