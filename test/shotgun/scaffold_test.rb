require_relative "../test_helper"
require "fileutils"
require "tmpdir"

class Shotgun::ScaffoldTest < Minitest::Test
  REL = Shotgun::Scaffold::DEFAULT_REL_PATH
  CONTAINER = File.expand_path("../../container", __dir__)

  # --- the template ----------------------------------------------------------

  def test_template_passes_the_image_contract
    report = Shotgun::Images.validate_contract(Shotgun::Scaffold.containerfile_text, path: REL)
    assert_equal Shotgun::Images::USER, report[:user]
    assert_equal Shotgun::Images::WORKDIR, report[:workdir]
    # the check accepts shell or JSON ENTRYPOINT form; the template uses JSON
    assert_includes [Shotgun::Images::ENTRYPOINT, "[\"#{Shotgun::Images::ENTRYPOINT}\"]"],
                    report[:entrypoint]
  end

  def test_template_is_frozen_and_reproducible
    assert_predicate Shotgun::Scaffold::TEMPLATE, :frozen?
    assert_equal Shotgun::Scaffold.containerfile_text, Shotgun::Scaffold.containerfile_text
  end

  def test_template_marks_the_customization_sections
    text = Shotgun::Scaffold.containerfile_text
    assert_match(/customize: apk packages/, text)
    assert_match(/customize: npm packages/, text)
    # contract values come from Images' constants — the single source — never
    # duplicated literals
    assert_includes text, "addgroup -g #{Shotgun::Images::GID} #{Shotgun::Images::USER}"
    assert_includes text, "adduser -D -u #{Shotgun::Images::UID}"
    assert_includes text, "USER #{Shotgun::Images::USER}"
    assert_includes text, "WORKDIR #{Shotgun::Images::WORKDIR}"
    assert_includes text, "ENTRYPOINT [\"#{Shotgun::Images::ENTRYPOINT}\"]"
  end

  # The embedded RUN blobs decode to the default image's companion files byte
  # for byte: the scaffold preserves the default recipe's behavior without the
  # repo needing (or the template referencing) a container/ directory.
  def test_embedded_blobs_are_the_default_image_s_companion_files
    written = embedded_files(Shotgun::Scaffold.containerfile_text)
    # compared as bytes (the blobs decode as ASCII-8BIT; the files are UTF-8)
    assert_equal File.read(File.join(CONTAINER, "storage.conf")).b,
                 written.fetch("/home/dev/.config/containers/storage.conf").b
    assert_equal File.read(File.join(CONTAINER, "containers.conf")).b,
                 written.fetch("/home/dev/.config/containers/containers.conf").b
    assert_equal File.read(File.join(CONTAINER, "entrypoint.sh")).b,
                 written.fetch("/usr/local/bin/shotgun-entrypoint").b
  end

  # --- Scaffold.run ----------------------------------------------------------

  def test_run_creates_the_file_dev_writable_and_updates_an_existing_config
    Dir.mktmpdir do |tmp|
      repo = repo_in(tmp)
      File.write(File.join(repo, ".pi-sandbox"),
                 "profile = \"repo\"\npaths = [\"vendor\"]\ngit = true\n# keep me\n")

      assert_equal REL, Shotgun::Scaffold.run(repo)

      assert_equal Shotgun::Scaffold.containerfile_text, File.read(File.join(repo, REL))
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
      assert_equal 1, config.lines.count { |line| line =~ /\Acontainerfile\s*=/ }, "no TOML duplicate key"
      assert_equal REL, Shotgun::Override.load(repo).containerfile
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

  def test_missing_repo_is_reported_descriptively
    error = assert_raises(Shotgun::Error) { Shotgun::Scaffold.run("/nonexistent/scaffold-repo") }
    assert_match(/repo directory not found/, error.message)
    assert_match(/\/nonexistent\/scaffold-repo/, error.message)
  end

  private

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
