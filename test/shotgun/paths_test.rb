require_relative "../test_helper"
require "fileutils"
require "tmpdir"

class Shotgun::PathsTest < Minitest::Test
  # Each test gets a throwaway $HOME and a repo inside it.
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    @repo = File.join(@home, "dev", "client")
    FileUtils.mkdir_p(@repo)
    @old_home = ENV["HOME"]
    ENV["HOME"] = @home
  end

  def teardown
    ENV["HOME"] = @old_home
    FileUtils.rm_rf(@tmp)
  end

  def test_inside_is_strictly_under_root
    assert Shotgun::Paths.inside?("/a/b/c", "/a/b")
    refute Shotgun::Paths.inside?("/a/b", "/a/b")
    refute Shotgun::Paths.inside?("/a/bc", "/a/b")
    refute Shotgun::Paths.inside?("/x", "/a/b")
  end

  def test_mask_source_is_an_empty_read_only_file_under_home
    source = Shotgun::Paths.mask_source
    assert_equal File.join(@home, ".cache", "shotgun", "empty"), source
    assert_equal 0, File.size(source)
    assert_equal 0o444, File.stat(source).mode & 0o777
    assert_equal source, Shotgun::Paths.mask_source, "reused on the next launch"
  end

  # whatever wrote into it, the overlay would no longer be empty
  def test_mask_source_refuses_a_non_empty_file
    source = Shotgun::Paths.mask_source
    File.chmod(0o644, source)
    File.write(source, "x")
    error = assert_raises(Shotgun::Error) { Shotgun::Paths.mask_source }
    assert_match(/must be an empty regular file/, error.message)
  end

  def test_mask_source_refuses_a_symlink
    FileUtils.mkdir_p(File.join(@home, ".cache", "shotgun"))
    File.write(File.join(@home, "notes.txt"), "")
    File.symlink(File.join(@home, "notes.txt"), File.join(@home, Shotgun::Paths::MASK_SOURCE))
    error = assert_raises(Shotgun::Error) { Shotgun::Paths.mask_source }
    assert_match(/is a symlink/, error.message)
    # one into a protected dir is refused before anything is touched
    FileUtils.mkdir_p(File.join(@home, ".ssh"))
    File.write(File.join(@home, ".ssh", "id_rsa"), "")
    File.delete(File.join(@home, Shotgun::Paths::MASK_SOURCE))
    File.symlink(File.join(@home, ".ssh", "id_rsa"), File.join(@home, Shotgun::Paths::MASK_SOURCE))
    error = assert_raises(Shotgun::Error) { Shotgun::Paths.mask_source }
    assert_match(/reaches ~\/\.ssh/, error.message)
  end

  # ~/.cache itself may be a link (to a cache disk, say); its target is
  # checked like any mount source
  def test_mask_source_refuses_a_cache_dir_that_reaches_a_protected_path
    FileUtils.mkdir_p(File.join(@home, ".ssh"))
    File.symlink(File.join(@home, ".ssh"), File.join(@home, ".cache"))
    error = assert_raises(Shotgun::Error) { Shotgun::Paths.mask_source }
    assert_match(/reaches ~\/\.ssh/, error.message)
    refute File.exist?(File.join(@home, ".ssh", "shotgun")), "nothing is created in the protected dir"
  end

  def test_repo_root_resolves_symlinks
    link = File.join(@tmp, "link")
    File.symlink(@repo, link)
    assert_equal @repo, Shotgun::Paths.repo_root(link)
  end

  def test_repo_root_refuses_a_missing_directory
    error = assert_raises(Shotgun::Error) { Shotgun::Paths.repo_root("/nonexistent/x") }
    assert_equal "/nonexistent/x: repo directory not found", error.message
  end

  def validate(*entries)
    Shotgun::Paths.expand_and_validate(@repo, entries)
  end

  def refused(entry, pattern)
    error = assert_raises(Shotgun::Error, entry) { validate(entry) }
    assert_match(pattern, error.message, entry)
  end

  def test_expands_home_relative_entry
    assert_equal [File.join(@home, ".bundle")], validate("~/.bundle")
  end

  def test_resolves_relative_entry_against_repo_root
    assert_equal [File.join(@repo, "tmp")], validate("tmp/")
  end

  def test_rejects_empty_entry
    refused("", /empty/)
  end

  def test_rejects_bare_home
    refused("~", /home directory/)
    refused("~/", /home directory/)
  end

  def test_rejects_ancestor_of_home
    refused("~/..", /ancestor of the home directory/)
  end

  def test_rejects_absolute_paths
    ["/", "/etc", File.join(@home, ".bundle")].each { |e| refused(e, /absolute paths are not allowed/) }
  end

  def test_rejects_tilde_user
    refused("~root/.ssh", /~user paths are not allowed/)
  end

  def test_rejects_home_entries_outside_dot_directories
    refused("~/dev/other-client", /dot-directory of home/)
    refused("~/.bundle/../dev/other-client", /dot-directory of home/)
  end

  def test_rejects_credential_stores_and_their_ancestors
    refused("~/.ssh", /protected path/)
    refused("~/.ssh/id_ed25519", /protected path/)
    refused("~/.config", /protected path/)
    refused("~/.config/gh", /protected path/)
    assert_equal [File.join(@home, ".config", "rubocop")], validate("~/.config/rubocop")
  end

  def test_rejects_host_agent_state_and_podman_storage
    refused("~/.pi", /protected path/)
    refused("~/.local/share/containers", /protected path/)
    refused("~/.local", /protected path/)
  end

  # Claude Code's and Codex's host state: only Harness's vetted files from
  # them reach a sandbox, read-only; no .pi-sandbox path may mount them
  def test_rejects_claude_code_and_codex_state
    refused("~/.claude", /protected path/)
    refused("~/.claude/projects", /protected path/)
    refused("~/.claude.json", /protected path/)
    refused("~/.codex", /protected path/)
    refused("~/.codex/sessions", /protected path/)
  end

  def test_rejects_the_approval_store
    refused("~/.config/shotgun", /protected path/)
    refused("~/.config/shotgun/approvals.json", /protected path/)
  end

  def test_rejects_the_agent_signing_key_store
    refused("~/.local/share/shotgun", /protected path/)
    refused("~/.local/share/shotgun/signing", /protected path/)
    refused("~/.local/share/shotgun/signing/agent_ed25519", /protected path/)
    refused("~/.local/share", /protected path/)
  end

  def test_rejects_herdr_config_and_state_dirs
    refused("~/.config/herdr", /protected path/)
    refused("~/.config/herdr/sessions/work/herdr.sock", /protected path/)
    refused("~/.local/state/herdr", /protected path/)
    refused("~/.local/state", /protected path/)
  end

  def test_rejects_symlink_to_herdr_dirs
    FileUtils.mkdir_p(File.join(@home, ".config", "herdr"))
    File.symlink(File.join(@home, ".config", "herdr"), File.join(@home, ".ctl"))
    refused("~/.ctl", /protected path/)
  end

  def test_refuses_a_repo_that_reaches_a_protected_path
    [File.join(@home, ".config"), File.join(@home, ".config", "shotgun"),
     File.join(@home, ".config", "herdr"), File.join(@home, ".local", "state", "herdr")].each do |dir|
      FileUtils.mkdir_p(dir)
      error = assert_raises(Shotgun::Error, dir) { Shotgun::Paths.validate_repo(dir) }
      assert_match(/protected path/, error.message)
    end
  end

  # A missing repo used to escape as a raw Errno::ENOENT from File.realpath,
  # crashing the CLI with a backtrace instead of a usage error.
  def test_refuses_a_missing_repo_as_a_shotgun_error
    missing = File.join(@tmp, "no-such-repo")
    error = assert_raises(Shotgun::Error, missing) { Shotgun::Paths.validate_repo(missing) }
    assert_match(/no such directory/i, error.message)
  end

  def test_refuses_a_repo_that_is_a_file
    file = File.join(@tmp, "not-a-dir")
    File.write(file, "x")
    error = assert_raises(Shotgun::Error, file) { Shotgun::Paths.validate_repo(file) }
    assert_match(/no such directory|not a directory/, error.message)
  end

  def test_mounts_home_entries_under_sandbox_home_and_skips_repo_relative
    FileUtils.mkdir_p(File.join(@home, ".bundle"))
    raw = ["~/.bundle", "tmp/"]
    mounts, skipped = Shotgun::Paths.mounts(raw, validate(*raw))
    assert_equal [[File.join(@home, ".bundle"), "/home/dev/.bundle"]], mounts
    assert_empty skipped
  end

  def test_mounts_stow_symlink_at_the_dotted_name
    target = File.join(@home, "dotfiles", "bundle")
    FileUtils.mkdir_p(target)
    File.symlink(target, File.join(@home, ".bundle"))
    mounts, = Shotgun::Paths.mounts(["~/.bundle/"], validate("~/.bundle/"))
    assert_equal [[target, "/home/dev/.bundle"]], mounts
  end

  def test_skips_missing_home_entries
    mounts, skipped = Shotgun::Paths.mounts(["~/.bundle"], validate("~/.bundle"))
    assert_empty mounts
    assert_equal ["~/.bundle"], skipped
  end

  def test_rejects_relative_entries_escaping_the_repo
    refused("../other-client", /escapes the repo/)
  end

  def test_rejects_repo_symlink_pointing_outside_the_repo
    File.symlink(File.join(@home, "dev"), File.join(@repo, "tmp"))
    refused("tmp", /symlink out of the repo/)
    refused("tmp/other-client", /symlink out of the repo/)
  end

  def test_rejects_dot_directory_symlink_to_home_or_credentials
    File.symlink(@home, File.join(@home, ".sneaky"))
    refused("~/.sneaky", /home directory/)
    FileUtils.mkdir_p(File.join(@home, ".ssh"))
    File.symlink(File.join(@home, ".ssh"), File.join(@home, ".keys"))
    refused("~/.keys", /protected path/)
  end

  def test_follows_stow_style_symlinks_out_of_dot_directories
    target = File.join(@home, "dotfiles", "bundle")
    FileUtils.mkdir_p(target)
    File.symlink(target, File.join(@home, ".bundle"))
    assert_equal [target], validate("~/.bundle")
  end

  def test_rejects_dangling_symlink
    File.symlink(File.join(@home, "gone"), File.join(@home, ".cache"))
    refused("~/.cache", /dangling symlink/)
  end

  # --- agent-state dirs (StateBroker)

  def test_state_dir_is_a_fresh_private_dir_per_session
    dir = Shotgun::Paths.state_dir("run-1")
    assert_equal File.join(@home, ".local", "state", "shotgun", "agent-state", "run-1"), dir
    assert_equal dir, Shotgun::Paths.state_dir_path("run-1")
    assert_equal 0o700, File.stat(dir).mode & 0o777
    File.write(File.join(dir, "leftover"), "x")
    assert_empty Dir.children(Shotgun::Paths.state_dir("run-1")), "a killed launcher's leftovers go"
  end

  def test_state_dir_refuses_ids_that_could_leave_its_root
    ["../x", "a/b", ".hidden", "", "x" * 65, "a b"].each do |id|
      assert_raises(Shotgun::Error, id) { Shotgun::Paths.state_dir_path(id) }
    end
  end

  def test_state_dir_refuses_a_symlink_on_its_path
    elsewhere = File.join(@tmp, "elsewhere")
    FileUtils.mkdir_p([elsewhere, File.join(@home, ".local")])
    File.symlink(elsewhere, File.join(@home, ".local", "state"))
    error = assert_raises(Shotgun::Error) { Shotgun::Paths.state_dir("run-1") }
    assert_match(/symlink/, error.message)
    assert_empty Dir.children(elsewhere)
  end

  def test_state_dir_refuses_a_symlinked_session_dir
    root = File.dirname(Shotgun::Paths.state_dir_path("run-1"))
    FileUtils.mkdir_p(root)
    File.symlink(File.join(@home, ".ssh"), File.join(root, "run-1"))
    assert_raises(Shotgun::Error) { Shotgun::Paths.state_dir("run-1") }
  end

  # herdr's control socket can type into any pane: never mount a dir holding it
  def test_state_dir_refuses_a_dir_holding_the_herdr_socket
    socket = File.join(Shotgun::Paths.state_dir_path("run-1"), "herdr.sock")
    error = assert_raises(Shotgun::Error) do
      Shotgun::Paths.state_dir("run-1", env: {"HERDR_SOCKET_PATH" => socket})
    end
    assert_match(/herdr's control socket/, error.message)
    refute File.exist?(File.dirname(socket))
    assert Shotgun::Paths.state_dir("run-1", env: {"HERDR_SOCKET_PATH" => File.join(@home, ".config/herdr/herdr.sock")})
  end

  def test_no_whitelist_reaches_the_agent_state_root
    refused("~/.local/state/shotgun", /protected/)
    refused("~/.local/state/shotgun/agent-state/run-1", /protected/)
  end

  def test_session_files_are_private_and_one_dir_per_session
    dir = Shotgun::Paths.session_files_path("run-1")
    assert_equal File.join(@home, ".local/state/shotgun/session-files/run-1"), dir
    refute File.exist?(dir), "naming it creates nothing"
    assert_equal dir, Shotgun::Paths.session_files("run-1", {"a.json" => "{}\n", "b.json" => "x"})
    assert_equal %w[a.json b.json], Dir.children(dir).sort
    assert_equal "x", File.read(File.join(dir, "b.json"))
    assert_equal 0o700, File.stat(dir).mode & 0o777
    assert_equal 0o600, File.stat(File.join(dir, "a.json")).mode & 0o777
    Shotgun::Paths.session_files("run-1", {"c.json" => ""})
    assert_equal %w[c.json], Dir.children(dir), "a killed launcher's leftovers go"
  end

  def test_session_files_refuse_bad_ids_names_and_symlinks
    ["", "..", "a/b", nil].each { |id| assert_raises(Shotgun::Error) { Shotgun::Paths.session_files_path(id) } }
    ["../x", "a/b", "", ".."].each do |name|
      assert_raises(Shotgun::Error, name) { Shotgun::Paths.session_files("run-1", {name => "x"}) }
    end
    refute File.exist?(Shotgun::Paths.session_files_path("run-1")), "a refused set leaves nothing"
    FileUtils.mkdir_p(File.join(@home, ".local/state/shotgun"))
    FileUtils.mkdir_p(File.join(@home, "elsewhere"))
    File.symlink(File.join(@home, "elsewhere"), File.join(@home, ".local/state/shotgun/session-files"))
    error = assert_raises(Shotgun::Error) { Shotgun::Paths.session_files("run-1", {"a" => ""}) }
    assert_match(/session files: refusing .*symlink/, error.message)
    assert_empty Dir.children(File.join(@home, "elsewhere"))
  end

  # no .pi-sandbox path can mount another session's files
  def test_session_files_are_protected
    Shotgun::Paths.session_files("run-1", {"a" => ""})
    error = assert_raises(Shotgun::Error) do
      Shotgun::Paths.expand_and_validate(@repo, ["~/.local/state/shotgun/session-files/run-1"])
    end
    assert_match(/protected path/, error.message)
  end
end
