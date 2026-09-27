require_relative "../test_helper"
require "fileutils"
require "tmpdir"

class Shotgun::GitDirTest < Minitest::Test
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @main = File.join(@tmp, "client")
    git("init", "-q", "-b", "main", @main)
    git("-C", @main, "commit", "-q", "--allow-empty", "-m", "init")
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def git(*args)
    system("git", "-c", "user.name=t", "-c", "user.email=t@t", *args, exception: true)
  end

  def test_plain_checkout_needs_no_mount
    assert_nil Shotgun::GitDir.mount(@main)
  end

  def test_worktree_mounts_the_common_dir_where_its_dot_git_points
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    common = File.join(@main, ".git")
    assert_equal [common, common], Shotgun::GitDir.mount(wt)
  end

  def test_relative_worktree_path_maps_relative_to_workspace
    wt = File.join(@tmp, "client-rel")
    git("-C", @main, "-c", "worktree.useRelativePaths=true", "worktree", "add", "-q", wt)
    skip "git too old for relative worktree paths" unless File.read(File.join(wt, ".git")).include?("gitdir: ..")
    assert_equal [File.join(@main, ".git"), "/client/.git"], Shotgun::GitDir.mount(wt)
  end

  def test_rejects_dot_git_file_pointing_at_non_git_dir
    repo = File.join(@tmp, "odd")
    FileUtils.mkdir_p(repo)
    File.write(File.join(repo, ".git"), "gitdir: #{@tmp}\n")
    assert_raises(Shotgun::Error) { Shotgun::GitDir.mount(repo) }
  end

  def test_plan_mounts_worktree_git_dir_and_says_so
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    common = File.join(@main, ".git")
    plan = Shotgun::Plan.for(wt, [])
    assert_includes plan.argv, "#{common}:#{common}:z"
    assert_includes plan.summary, "mounting: #{common} → #{common} (git worktree)"
  end
end
