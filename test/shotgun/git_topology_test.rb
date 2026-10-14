require_relative "../test_helper"
require "fileutils"
require "tmpdir"

# The workspace's git metadata is checked on the host, by reading files: a
# path that doesn't exist yet can't be pinned with a mount. Each test plants
# what an agent could, the way it could from /workspace, and never runs host
# git against the planted repo.
class Shotgun::GitTopologyTest < Minitest::Test
  GT = Shotgun::GitTopology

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

  # A git dir whose config would run a command on the next host `git status`.
  def plant_git_dir(path)
    git("init", "-q", "--bare", path)
    File.write(File.join(path, "config"), "[core]\n\tfsmonitor = touch #{@tmp}/pwned\n", mode: "a")
    path
  end

  def worktree(name = "client-feature", *opts)
    wt = File.join(@tmp, name)
    git("-C", @main, *opts, "worktree", "add", "-q", wt)
    wt
  end

  # --- verify!: refuse before launch ---

  def test_verify_accepts_a_plain_checkout
    assert_nil GT.verify!(@main)
  end

  def test_verify_accepts_a_dir_with_no_git
    plain = File.join(@tmp, "plain")
    FileUtils.mkdir_p(plain)
    assert_nil GT.verify!(plain)
  end

  def test_verify_refuses_a_main_checkout_with_a_commondir
    plant_git_dir(File.join(@main, "evil"))
    File.write(File.join(@main, ".git", "commondir"), "#{@main}/evil\n")
    error = assert_raises(Shotgun::Error) { GT.verify!(@main) }
    assert_includes error.message, File.join(@main, ".git", "commondir")
    assert_match(/cat /, error.message)
    assert_match(/don't run git/i, error.message)
  end

  def test_verify_refuses_a_commondir_that_is_not_a_regular_file
    File.mkfifo(File.join(@main, ".git", "commondir"))
    assert_raises(Shotgun::Error) { GT.verify!(@main) }
  end

  def test_verify_accepts_a_linked_worktree
    assert_nil GT.verify!(worktree)
  end

  def test_verify_accepts_a_linked_worktree_with_relative_paths
    wt = worktree("client-rel", "-c", "worktree.useRelativePaths=true")
    skip "git too old for relative worktree paths" unless File.read(File.join(wt, ".git")).include?("gitdir: ..")
    assert_nil GT.verify!(wt)
  end

  # The repro: the common dir is writable from the sandbox, so the agent
  # renames worktrees/<name> aside and recreates it with a commondir of its
  # own. The worktree's .git file (read-only) still names the same path.
  def test_verify_refuses_a_worktree_whose_commondir_was_redirected
    wt = worktree
    entry = File.join(@main, ".git", "worktrees", "client-feature")
    File.rename(entry, "#{entry}.aside")
    FileUtils.cp_r("#{entry}.aside", entry)
    evil = plant_git_dir(File.join(wt, "evil"))
    File.write(File.join(entry, "commondir"), "#{evil}\n")
    error = assert_raises(Shotgun::Error) { GT.verify!(wt) }
    assert_includes error.message, File.join(entry, "commondir")
    assert_includes error.message, evil
  end

  # A symlinked worktrees/ dir would make "../.." resolve, physically, into
  # a planted git dir even though the commondir text is unchanged.
  def test_verify_refuses_a_worktree_reached_through_a_symlinked_worktrees_dir
    wt = worktree
    common = File.join(@main, ".git")
    evil = plant_git_dir(File.join(wt, "evil"))
    FileUtils.mv(File.join(common, "worktrees"), File.join(evil, "worktrees"))
    File.symlink(File.join(evil, "worktrees"), File.join(common, "worktrees"))
    assert_raises(Shotgun::Error) { GT.verify!(wt) }
  end

  def test_verify_refuses_a_worktree_whose_common_dir_has_a_commondir
    wt = worktree
    plant_git_dir(File.join(wt, "evil"))
    File.write(File.join(@main, ".git", "commondir"), "#{wt}/evil\n")
    error = assert_raises(Shotgun::Error) { GT.verify!(wt) }
    assert_includes error.message, File.join(@main, ".git", "commondir")
  end

  # --- snapshot / changes: warn after the session ---

  def test_no_changes_when_nothing_happened
    before = GT.snapshot(@main)
    File.write(File.join(@main, "file.txt"), "work")
    assert_empty GT.changes(before, GT.snapshot(@main))
  end

  def test_reports_a_nested_repo_planted_anywhere
    before = GT.snapshot(@main)
    plant_git_dir(File.join(@main, "vendor", "lib", ".git"))
    assert_equal ["new: vendor/lib/.git"], GT.changes(before, GT.snapshot(@main))
  end

  # Pruning node_modules would be a hiding place: the agent picks names.
  def test_does_not_prune_dependency_dirs
    before = GT.snapshot(@main)
    git("init", "-q", File.join(@main, "node_modules", "pkg"))
    assert_equal ["new: node_modules/pkg/.git"], GT.changes(before, GT.snapshot(@main))
  end

  def test_reports_a_git_init_in_a_dir_that_had_no_git
    plain = File.join(@tmp, "plain")
    FileUtils.mkdir_p(plain)
    before = GT.snapshot(plain)
    git("init", "-q", plain)
    assert_equal ["new: .git"], GT.changes(before, GT.snapshot(plain))
  end

  def test_reports_dot_git_files_and_symlinks
    before = GT.snapshot(@main)
    FileUtils.mkdir_p(File.join(@main, "a"))
    FileUtils.mkdir_p(File.join(@main, "b"))
    File.write(File.join(@main, "a", ".git"), "gitdir: ../evil\n")
    File.symlink("../evil", File.join(@main, "b", ".git"))
    assert_equal ["new: a/.git", "new: b/.git"], GT.changes(before, GT.snapshot(@main))
  end

  def test_reports_a_changed_config_or_hook_in_an_existing_nested_repo
    nested = File.join(@main, "sub")
    git("init", "-q", nested)
    before = GT.snapshot(@main)
    File.write(File.join(nested, ".git", "config"), "[core]\n\tfsmonitor = true\n", mode: "a")
    assert_equal ["changed: sub/.git"], GT.changes(before, GT.snapshot(@main))
    before = GT.snapshot(@main)
    File.write(File.join(nested, ".git", "hooks", "pre-commit"), "#!/bin/sh\n")
    assert_equal ["changed: sub/.git"], GT.changes(before, GT.snapshot(@main))
  end

  # A gitlink plus .gitmodules pointing at a git dir the agent planted under
  # .git/modules: `git submodule update` would reuse that dir and its hooks.
  def test_reports_a_planted_submodule
    before = GT.snapshot(@main)
    plant_git_dir(File.join(@main, ".git", "modules", "libs", "evil"))
    FileUtils.mkdir_p(File.join(@main, "libs", "evil"))
    File.write(File.join(@main, "libs", "evil", ".git"), "gitdir: ../../.git/modules/libs/evil\n")
    File.write(File.join(@main, ".gitmodules"), "[submodule \"evil\"]\n\tpath = libs/evil\n\turl = ./x\n")
    assert_equal ["new: .git/modules/libs/evil", "new: libs/evil/.git"],
                 GT.changes(before, GT.snapshot(@main))
  end

  def test_reports_a_commondir_planted_in_the_main_checkout
    before = GT.snapshot(@main)
    File.write(File.join(@main, ".git", "commondir"), "#{@main}/evil\n")
    assert_includes GT.changes(before, GT.snapshot(@main)), "new: .git/commondir"
  end

  def test_reports_a_redirected_worktree_commondir
    wt = worktree
    before = GT.snapshot(wt)
    entry = File.join(@main, ".git", "worktrees", "client-feature")
    evil = plant_git_dir(File.join(wt, "evil"))
    File.write(File.join(entry, "commondir"), "#{evil}\n")
    changes = GT.changes(before, GT.snapshot(wt))
    assert_includes changes, "changed: #{entry}/commondir"
    assert_includes changes, "new: evil (bare git dir)"
  end

  # `cd evil && git log` uses a bare repo found by discovery, pager and all.
  def test_reports_a_bare_repo_planted_in_the_workspace
    before = GT.snapshot(@main)
    plant_git_dir(File.join(@main, "packages", "evil"))
    assert_equal ["new: packages/evil (bare git dir)"], GT.changes(before, GT.snapshot(@main))
  end

  # review = the comparison plus the launch-time redirect check, rerun.
  def test_review_adds_the_redirect_check
    before = GT.snapshot(@main)
    File.write(File.join(@main, ".git", "commondir"), "#{@main}/evil\n")
    review = GT.review(@main, before)
    assert_includes review, "new: .git/commondir"
    assert(review.any? { |line| line.start_with?("redirect: ") && line.include?(".git/commondir") }, review.inspect)
    File.delete(File.join(@main, ".git", "commondir"))
    assert_empty GT.review(@main, GT.snapshot(@main))
  end

  def test_reports_a_dir_that_became_unreadable
    skip "root reads everything" if Process.uid.zero?
    before = GT.snapshot(@main)
    hidden = File.join(@main, "hidden")
    FileUtils.mkdir_p(File.join(hidden, "x"))
    File.chmod(0o000, hidden)
    assert_equal ["unreadable: hidden"], GT.changes(before, GT.snapshot(@main))
  ensure
    File.chmod(0o755, hidden) if hidden
  end

  def test_warning_lines_name_each_change_and_say_not_to_run_git
    lines = GT.warning_lines(["new: sub/.git", "changed: .git/commondir"])
    text = lines.join("\n")
    assert_match(/WARNING/, lines.first)
    assert_includes text, "new: sub/.git"
    assert_includes text, "changed: .git/commondir"
    assert_match(/don't run git/i, text)
    assert_empty GT.warning_lines([])
  end
end
