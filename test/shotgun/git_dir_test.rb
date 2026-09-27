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

  def test_plain_checkout_guards_hooks_and_config_and_pins_dot_git
    dotgit = File.join(@main, ".git")
    FileUtils.rm_rf(File.join(dotgit, "hooks"))
    assert_equal [
      [dotgit, "/workspace/.git", "rw"],
      ["#{dotgit}/hooks", "/workspace/.git/hooks", "ro"],
      ["#{dotgit}/config", "/workspace/.git/config", "ro"]
    ], Shotgun::GitDir.guards(@main)
    assert File.directory?(File.join(dotgit, "hooks")), "missing hooks dir is created so it can be bound"
  end

  def test_worktree_guards_its_dot_git_file_and_the_common_hooks_and_config
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    common = File.join(@main, ".git")
    assert_equal [
      [File.join(wt, ".git"), "/workspace/.git", "ro"],
      ["#{common}/hooks", "#{common}/hooks", "ro"],
      ["#{common}/config", "#{common}/config", "ro"]
    ], Shotgun::GitDir.guards(wt)
  end

  def test_worktree_config_is_guarded_for_every_worktree_when_enabled
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    git("-C", @main, "config", "extensions.worktreeConfig", "true")
    common = File.join(@main, ".git")
    guards = Shotgun::GitDir.guards(wt)
    %W[#{common}/config.worktree #{common}/worktrees/client-feature/config.worktree].each do |path|
      assert_includes guards, [path, path, "ro"]
      assert File.file?(path), "missing #{path} is created so the agent can't plant one"
    end
  end

  def test_worktree_config_is_left_alone_when_not_enabled
    refute(Shotgun::GitDir.guards(@main).any? { |host, _, _| host.end_with?("config.worktree") })
    refute File.exist?(File.join(@main, ".git", "config.worktree"))
  end

  def test_git_dir_inside_the_repo_is_pinned_and_guarded
    repo = File.join(@tmp, "sep")
    git("init", "-q", "--separate-git-dir", File.join(repo, "gitdir"), repo)
    assert_equal [
      [File.join(repo, ".git"), "/workspace/.git", "ro"],
      [File.join(repo, "gitdir"), "/workspace/gitdir", "rw"],
      [File.join(repo, "gitdir", "hooks"), "/workspace/gitdir/hooks", "ro"],
      [File.join(repo, "gitdir", "config"), "/workspace/gitdir/config", "ro"]
    ], Shotgun::GitDir.guards(repo)
  end

  def test_no_git_dir_needs_no_guards
    assert_equal [], Shotgun::GitDir.guards(@tmp)
  end

  def test_rejects_symlinked_dot_git
    repo = File.join(@tmp, "linked")
    FileUtils.mkdir_p(repo)
    File.symlink(File.join(@main, ".git"), File.join(repo, ".git"))
    assert_raises(Shotgun::Error) { Shotgun::GitDir.guards(repo) }
  end

  def test_plan_binds_hooks_and_config_read_only_in_a_plain_checkout
    plan = Shotgun::Plan.for(@main, [])
    dotgit = File.join(@main, ".git")
    assert_includes plan.argv, "#{dotgit}:/workspace/.git:rw"
    assert_includes plan.argv, "#{dotgit}/hooks:/workspace/.git/hooks:ro"
    assert_includes plan.argv, "#{dotgit}/config:/workspace/.git/config:ro"
    assert_includes plan.summary, "read-only: git hooks and config"
  end

  def test_plan_binds_common_hooks_and_config_read_only_in_a_worktree
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    common = File.join(@main, ".git")
    argv = Shotgun::Plan.for(wt, []).argv
    binds = argv.each_cons(2).select { |f, _| f == "-v" }.map(&:last)
    at = binds.index("#{common}:#{common}:z")
    refute_nil at
    assert_includes binds, "#{wt}/.git:/workspace/.git:ro"
    # children after the common dir they sit in
    assert_operator binds.index("#{common}/hooks:#{common}/hooks:ro"), :>, at
    assert_operator binds.index("#{common}/config:#{common}/config:ro"), :>, at
  end

  def test_head
    head = IO.popen(["git", "-C", @main, "rev-parse", "HEAD"], &:read).strip
    assert_match(/\A\h{40}\z/, head)
    assert_equal head, Shotgun::GitDir.head(@main)

    empty = File.join(@tmp, "empty")
    git("init", "-q", empty)
    error = assert_raises(Shotgun::Error) { Shotgun::GitDir.head(empty) }
    assert_match(/git = true needs a git repo with at least one commit/, error.message)

    plain = File.join(@tmp, "plain")
    FileUtils.mkdir_p(plain)
    assert_raises(Shotgun::Error) { Shotgun::GitDir.head(plain) }
    # a subdirectory of a repo is not a repo of its own
    sub = File.join(@main, "sub")
    FileUtils.mkdir_p(sub)
    assert_raises(Shotgun::Error) { Shotgun::GitDir.head(sub) }
  end

  def test_identity
    with_env("GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_SYSTEM" => "/dev/null", "GIT_CONFIG_NOSYSTEM" => "1") do
      assert_equal({name: nil, email: nil}, Shotgun::GitDir.identity(@main))
      git("-C", @main, "config", "user.email", "local@example.com")
      assert_equal({name: nil, email: "local@example.com"}, Shotgun::GitDir.identity(@main))
      git("-C", @main, "config", "user.name", "Local Dev")
      assert_equal({name: "Local Dev", email: "local@example.com"}, Shotgun::GitDir.identity(@main))
      git("-C", @main, "config", "user.name", "")
      assert_nil Shotgun::GitDir.identity(@main)[:name]
    end
  end

  def test_mount_under_host_root
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    common = File.join(@main, ".git")
    # an absolute gitdir: line stays where it is, under any root
    assert_equal [common, common], Shotgun::GitDir.mount(wt, root: "/host")

    rel = File.join(@tmp, "client-rel")
    git("-C", @main, "-c", "worktree.useRelativePaths=true", "worktree", "add", "-q", rel)
    if File.read(File.join(rel, ".git")).include?("gitdir: ..")
      assert_equal [common, "/client/.git"], Shotgun::GitDir.mount(rel, root: "/host")
      # a deeper root translates the relative path under it
      assert_equal [common, "/sandbox/client/.git"], Shotgun::GitDir.mount(rel, root: "/sandbox/host")
    end

    repo = File.join(@tmp, "odd")
    FileUtils.mkdir_p(repo)
    File.write(File.join(repo, ".git"), "gitdir: #{@tmp}\n")
    assert_raises(Shotgun::Error) { Shotgun::GitDir.mount(repo, root: "/host") }
  end

  private

  def with_env(vars)
    old = vars.to_h { |k, _| [k, ENV[k]] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    old.each { |k, v| ENV[k] = v }
  end
end
