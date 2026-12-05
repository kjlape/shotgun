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

  # a bare-bones git dir, as git lays one out under .git/modules/<name>
  def git_dir_at(path)
    git("init", "-q", "--bare", path)
    path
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

  # a relative gitdir: line is translated against the sandbox root, with ..
  # clamped at /, so a main checkout named like a sandbox path would land on it
  def test_relative_worktree_path_that_lands_on_a_sandbox_path_is_refused
    %w[workspace host].each do |name|
      main = File.join(@tmp, "q", name)
      wt = File.join(@tmp, "q", "wt-#{name}")
      git("init", "-q", "-b", "main", main)
      git("-C", main, "commit", "-q", "--allow-empty", "-m", "init")
      git("-C", main, "-c", "worktree.useRelativePaths=true", "worktree", "add", "-q", wt)
      skip "git too old for relative worktree paths" unless File.read(File.join(wt, ".git")).include?("gitdir: ..")
      %w[/workspace /host].each do |root|
        error = assert_raises(Shotgun::Error) { Shotgun::GitDir.mount(wt, root: root) }
        assert_match %r{lands on /#{name}/\.git in the sandbox}, error.message
      end
    end
  end

  def test_sandbox_path_check_covers_ancestors_and_the_state_volume
    [%w[/workspace/.git /workspace], %w[/host /host], %w[/home/dev/.pi/x /home/dev/.pi],
     %w[/home /home/dev/.pi], %w[/home/dev /home/dev/.pi]].each do |path, reserved|
      assert_equal reserved, Shotgun::GitDir.sandbox_clash(path), path
    end
    %w[/dev/client/.git /client/.git /home/dev/client/.git /hostile/.git /workspaces/.git].each do |path|
      assert_nil Shotgun::GitDir.sandbox_clash(path), path
    end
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

  # a submodule's git dir under .git/modules is as writable as .git itself,
  # and host `git status` recurses into submodules, running their fsmonitor
  def test_submodule_hooks_and_config_are_guarded_recursively
    dotgit = File.join(@main, ".git")
    sub = git_dir_at(File.join(dotgit, "modules", "libs", "sub"))
    nested = git_dir_at(File.join(sub, "modules", "deep"))
    FileUtils.rm_rf(File.join(nested, "hooks"))
    FileUtils.rm_f(File.join(nested, "config"))
    FileUtils.mkdir_p(File.join(dotgit, "modules", "not-a-git-dir"))
    guards = Shotgun::GitDir.guards(@main)
    assert_equal [
      ["#{sub}/hooks", "/workspace/.git/modules/libs/sub/hooks", "ro"],
      ["#{sub}/config", "/workspace/.git/modules/libs/sub/config", "ro"],
      ["#{nested}/hooks", "/workspace/.git/modules/libs/sub/modules/deep/hooks", "ro"],
      ["#{nested}/config", "/workspace/.git/modules/libs/sub/modules/deep/config", "ro"]
    ], guards.drop(3)
    assert File.directory?(File.join(nested, "hooks")), "missing module hooks dir is created so it can be bound"
    assert File.file?(File.join(nested, "config")), "missing module config is created so it can be bound"
  end

  def test_worktree_guards_submodules_in_the_common_dir_and_per_worktree_dirs
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    common = File.join(@main, ".git")
    shared = git_dir_at(File.join(common, "modules", "sub"))
    own = git_dir_at(File.join(common, "worktrees", "client-feature", "modules", "sub"))
    guards = Shotgun::GitDir.guards(wt)
    [shared, own].each do |dir|
      assert_includes guards, ["#{dir}/hooks", "#{dir}/hooks", "ro"]
      assert_includes guards, ["#{dir}/config", "#{dir}/config", "ro"]
    end
  end

  def test_symlinked_module_dirs_are_not_followed
    dotgit = File.join(@main, ".git")
    elsewhere = git_dir_at(File.join(@tmp, "elsewhere"))
    FileUtils.mkdir_p(File.join(dotgit, "modules"))
    File.symlink(elsewhere, File.join(dotgit, "modules", "sub"))
    assert_equal 3, Shotgun::GitDir.guards(@main).size
  end

  def test_plan_binds_submodule_hooks_and_config_read_only
    git("init", "-q", "-b", "main", File.join(@tmp, "sub"))
    git("-C", File.join(@tmp, "sub"), "commit", "-q", "--allow-empty", "-m", "s")
    git("-C", @main, "-c", "protocol.file.allow=always", "submodule", "add", "-q", File.join(@tmp, "sub"), "libs/sub")
    mod = File.join(@main, ".git", "modules", "libs", "sub")
    assert File.directory?(mod), "git keeps the submodule's git dir under .git/modules"
    argv = Shotgun::Plan.for(@main, []).argv
    assert_includes argv, "#{mod}/hooks:/workspace/.git/modules/libs/sub/hooks:ro"
    assert_includes argv, "#{mod}/config:/workspace/.git/modules/libs/sub/config:ro"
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
    assert_includes plan.summary, "read-only: git hooks, config and core.hooksPath dir"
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

  # core.hooksPath names a directory host git runs hooks from; in the repo
  # it is as writable as /workspace unless it is bound read-only too
  def test_relative_hooks_path_in_the_repo_is_bound_read_only
    git("-C", @main, "config", "core.hooksPath", ".githooks")
    guards = Shotgun::GitDir.guards(@main)
    assert_includes guards, [File.join(@main, ".githooks"), "/workspace/.githooks", "ro"]
    assert File.directory?(File.join(@main, ".githooks")), "missing hooks dir is created so it can be bound"
    assert_operator guards.index { |g| g[1] == "/workspace/.githooks" }, :>, guards.index { |g| g[1] == "/workspace/.git" }
  end

  def test_hooks_path_outside_the_repo_needs_no_guard
    outside = File.join(@tmp, "elsewhere")
    FileUtils.mkdir_p(outside)
    git("-C", @main, "config", "core.hooksPath", outside)
    assert_equal 3, Shotgun::GitDir.guards(@main).size
  end

  def test_symlinked_hooks_path_is_bound_at_its_real_location
    FileUtils.mkdir_p(File.join(@main, "real-hooks"))
    File.symlink("real-hooks", File.join(@main, "link-hooks"))
    git("-C", @main, "config", "core.hooksPath", "link-hooks")
    assert_includes Shotgun::GitDir.guards(@main), [File.join(@main, "real-hooks"), "/workspace/real-hooks", "ro"]
    outside = File.join(@tmp, "elsewhere")
    FileUtils.mkdir_p(outside)
    File.symlink(outside, File.join(@main, "out-hooks"))
    git("-C", @main, "config", "core.hooksPath", "out-hooks")
    assert_equal 3, Shotgun::GitDir.guards(@main).size, "a link out of the repo resolves outside it"
  end

  def test_hooks_path_set_through_an_include_is_found
    File.write(File.join(@tmp, "extra.cfg"), "[core]\n\thooksPath = .githooks\n")
    git("-C", @main, "config", "include.path", File.join(@tmp, "extra.cfg"))
    assert_includes Shotgun::GitDir.guards(@main).map { |g| g[1] }, "/workspace/.githooks"
  end

  # git follows include.path, so the file it names is config the agent must
  # not be able to edit when it sits in the repo or the writable .git
  def test_include_path_target_in_the_git_dir_is_bound_read_only
    git("-C", @main, "config", "include.path", "extra.cfg")
    guards = Shotgun::GitDir.guards(@main)
    assert_includes guards, [File.join(@main, ".git", "extra.cfg"), "/workspace/.git/extra.cfg", "ro"]
    assert File.file?(File.join(@main, ".git", "extra.cfg")), "missing include target is created so it can be bound"
  end

  def test_include_path_in_config_worktree_is_bound_read_only
    git("-C", @main, "config", "extensions.worktreeConfig", "true")
    git("-C", @main, "config", "--worktree", "include.path", "extra.cfg")
    git("-C", @main, "config", "--worktree", "includeIf.gitdir:/nowhere/.path", "../other.cfg")
    guards = Shotgun::GitDir.guards(@main)
    assert_includes guards, [File.join(@main, ".git", "extra.cfg"), "/workspace/.git/extra.cfg", "ro"]
    assert_includes guards, [File.join(@main, "other.cfg"), "/workspace/other.cfg", "ro"]
  end

  def test_include_path_in_a_linked_worktrees_config_worktree_is_bound_read_only
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    git("-C", @main, "config", "extensions.worktreeConfig", "true")
    git("-C", wt, "config", "--worktree", "include.path", "extra.cfg")
    git("-C", wt, "config", "--worktree", "--add", "include.path", "../wt-other.cfg")
    guards = Shotgun::GitDir.guards(wt)
    gitdir = File.join(@main, ".git", "worktrees", "client-feature")
    assert_includes guards, [File.join(gitdir, "extra.cfg"), File.join(gitdir, "extra.cfg"), "ro"]
    assert_includes guards, [File.join(@main, ".git", "worktrees", "wt-other.cfg"),
                             File.join(@main, ".git", "worktrees", "wt-other.cfg"), "ro"]
  end

  def test_include_path_targets_in_the_work_tree_are_bound_including_nested_and_conditional
    File.write(File.join(@main, ".gitconfig-local"), "[include]\n\tpath = nested.cfg\n")
    git("-C", @main, "config", "include.path", "../.gitconfig-local")
    git("-C", @main, "config", "includeIf.gitdir:/nowhere/.path", "../other.cfg")
    guards = Shotgun::GitDir.guards(@main)
    assert_includes guards, [File.join(@main, ".gitconfig-local"), "/workspace/.gitconfig-local", "ro"]
    assert_includes guards, [File.join(@main, "other.cfg"), "/workspace/other.cfg", "ro"]
    assert_includes guards, [File.join(@main, "nested.cfg"), "/workspace/nested.cfg", "ro"]
  end

  def test_include_path_target_outside_the_repo_needs_no_guard
    File.write(File.join(@tmp, "outside.cfg"), "")
    git("-C", @main, "config", "include.path", File.join(@tmp, "outside.cfg"))
    assert_equal 3, Shotgun::GitDir.guards(@main).size
  end

  def test_include_path_target_that_reaches_the_repo_root_is_refused
    git("-C", @main, "config", "include.path", @main)
    error = assert_raises(Shotgun::Error) { Shotgun::GitDir.guards(@main) }
    assert_match(/include path/, error.message)
  end

  def test_include_path_target_in_a_common_dir_is_bound_at_its_container_path
    wt = File.join(@tmp, "wt-inc")
    git("-C", @main, "worktree", "add", "-q", wt, "-b", "inc")
    common = File.join(File.realpath(@main), ".git")
    git("-C", @main, "config", "include.path", File.join(common, "extra.cfg"))
    assert_includes Shotgun::GitDir.guards(wt), [File.join(common, "extra.cfg"), File.join(common, "extra.cfg"), "ro"]
  end

  def test_hooks_path_under_home_resolves_against_home
    home = File.join(@tmp, "home")
    FileUtils.mkdir_p(File.join(home, "hooks"))
    git("-C", @main, "config", "core.hooksPath", "~/hooks")
    with_env("HOME" => home) { assert_equal 3, Shotgun::GitDir.guards(@main).size }
  end

  def test_hooks_path_inside_the_git_hooks_dir_is_already_covered
    git("-C", @main, "config", "core.hooksPath", ".git/hooks/custom")
    assert_equal 3, Shotgun::GitDir.guards(@main).size
  end

  def test_hooks_path_at_the_repo_root_or_the_git_dir_is_refused
    [".", @main, ".git"].each do |value|
      git("-C", @main, "config", "core.hooksPath", value)
      error = assert_raises(Shotgun::Error, value) { Shotgun::GitDir.guards(@main) }
      assert_match(/core\.hooksPath/, error.message)
    end
  end

  # the parent holds the repo, not its hooks: nothing in the writable tree runs
  def test_hooks_path_at_a_parent_of_the_repo_needs_no_guard
    git("-C", @main, "config", "core.hooksPath", "..")
    assert_equal 3, Shotgun::GitDir.guards(@main).size
  end

  def test_hooks_path_reaching_a_protected_dir_is_refused
    home = File.join(@tmp, "home")
    repo = File.join(home, ".ssh", "repo")
    FileUtils.mkdir_p(repo)
    git("init", "-q", "-b", "main", repo)
    git("-C", repo, "config", "core.hooksPath", ".githooks")
    with_env("HOME" => home) do
      error = assert_raises(Shotgun::Error) { Shotgun::GitDir.guards(repo) }
      assert_match(/~\/\.ssh/, error.message)
    end
  end

  def test_worktree_hooks_path_resolves_against_the_worktree
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    git("-C", @main, "config", "core.hooksPath", ".githooks")
    assert_includes Shotgun::GitDir.guards(wt), [File.join(wt, ".githooks"), "/workspace/.githooks", "ro"]
  end

  def test_hooks_path_in_config_worktree_is_bound_read_only
    git("-C", @main, "config", "extensions.worktreeConfig", "true")
    git("-C", @main, "config", "--worktree", "core.hooksPath", ".githooks")
    assert_includes Shotgun::GitDir.guards(@main), [File.join(@main, ".githooks"), "/workspace/.githooks", "ro"]
  end

  def test_hooks_path_in_a_linked_worktrees_config_worktree_resolves_against_it
    wt = File.join(@tmp, "client-feature")
    git("-C", @main, "worktree", "add", "-q", wt)
    git("-C", @main, "config", "extensions.worktreeConfig", "true")
    git("-C", wt, "config", "--worktree", "core.hooksPath", ".githooks")
    assert_includes Shotgun::GitDir.guards(wt), [File.join(wt, ".githooks"), "/workspace/.githooks", "ro"]
  end

  def test_submodule_with_its_own_hooks_path_gets_its_work_tree_bound
    git("init", "-q", "-b", "main", File.join(@tmp, "sub"))
    git("-C", File.join(@tmp, "sub"), "commit", "-q", "--allow-empty", "-m", "s")
    git("-C", @main, "-c", "protocol.file.allow=always", "submodule", "add", "-q", File.join(@tmp, "sub"), "libs/sub")
    git("-C", File.join(@main, ".git", "modules", "libs", "sub"), "config", "core.hooksPath", ".githooks")
    assert_includes Shotgun::GitDir.guards(@main),
                    [File.join(@main, "libs", "sub", ".githooks"), "/workspace/libs/sub/.githooks", "ro"]
  end

  def test_plan_binds_the_hooks_path_read_only
    git("-C", @main, "config", "core.hooksPath", ".githooks")
    assert_includes Shotgun::Plan.for(@main, []).argv, "#{@main}/.githooks:/workspace/.githooks:ro"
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
