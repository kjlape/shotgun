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
    refused("~/.ssh", /credential store/)
    refused("~/.ssh/id_ed25519", /credential store/)
    refused("~/.config", /credential store/)
    refused("~/.config/gh", /credential store/)
    assert_equal [File.join(@home, ".config", "rubocop")], validate("~/.config/rubocop")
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
    refused("~/.keys", /credential store/)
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
end
