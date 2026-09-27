require_relative "../test_helper"
require "fileutils"
require "tmpdir"

class Shotgun::PathsTest < Minitest::Test
  def test_expands_home_relative_entry
    Dir.mktmpdir do |repo|
      result = Shotgun::Paths.expand_and_validate(repo, ["~/.bundle"])
      assert_equal File.expand_path("~/.bundle"), result.first
    end
  end

  def test_resolves_relative_entry_against_repo_root
    Dir.mktmpdir do |repo|
      result = Shotgun::Paths.expand_and_validate(repo, ["tmp/"])
      assert_equal File.join(File.expand_path(repo), "tmp"), result.first
    end
  end

  def test_rejects_bare_home
    Dir.mktmpdir do |repo|
      error = assert_raises(Shotgun::Error) { Shotgun::Paths.expand_and_validate(repo, ["~"]) }
      assert_match(/home directory/, error.message)
    end
  end

  def test_rejects_empty_entry
    Dir.mktmpdir do |repo|
      assert_raises(Shotgun::Error) { Shotgun::Paths.expand_and_validate(repo, [""]) }
    end
  end

  def test_rejects_ancestor_of_home
    parent = File.expand_path("..", ENV["HOME"])
    Dir.mktmpdir do |repo|
      error = assert_raises(Shotgun::Error) { Shotgun::Paths.expand_and_validate(repo, [parent]) }
      assert_match(/ancestor of the home directory/, error.message)
    end
  end
end
