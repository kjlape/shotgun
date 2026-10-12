require_relative "../test_helper"
require "digest"
require "fileutils"
require "open3"
require "tmpdir"

# Real git clones in a tmpdir, read without podman unshare (wrap: []). Every
# check also proves the clone is byte-for-byte unchanged and that the
# inspector's temp dir is gone afterwards.
class Shotgun::WorkspaceStatusTest < Minitest::Test
  GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"].freeze

  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @scratch = File.join(@tmp, "scratch")
    FileUtils.mkdir_p(@scratch)
    @tmpdir_was = ENV["TMPDIR"]
    @host = File.join(@tmp, "host")
    git("init", "-q", "-b", "master", @host)
    File.write(File.join(@host, "a.txt"), "one\ntwo\n")
    File.write(File.join(@host, "tool.sh"), "#!/bin/sh\n")
    File.write(File.join(@host, ".gitignore"), "build/\n*.log\n")
    File.write(File.join(@host, "keep.log"), "tracked though ignored\n")
    git("-C", @host, "add", "-f", ".")
    git("-C", @host, "commit", "-q", "-m", "base")
    @canary = File.join(@tmp, "canary")
    @hook = File.join(@tmp, "poison.sh")
    File.write(@hook, "#!/bin/sh\ntouch #{@canary}\ncat\n")
    File.chmod(0o755, @hook)
  end

  def teardown
    ENV["TMPDIR"] = @tmpdir_was
    FileUtils.rm_rf(@tmp)
  end

  def test_clean_clone_and_ignored_untracked_output_are_clean
    c = clone
    refute dirty?(c)
    FileUtils.mkdir_p(File.join(c, "build"))
    File.write(File.join(c, "build", "out.o"), "x")
    File.write(File.join(c, "debug.log"), "x")
    refute dirty?(c)
    commit(c, "agent work")
    refute dirty?(c), "new commits alone are not uncommitted work"
  end

  def test_ordinary_changes_are_dirty
    cases = {
      "unstaged edit" => ->(c) { File.write(File.join(c, "a.txt"), "changed\n") },
      "staged edit" => ->(c) { File.write(File.join(c, "a.txt"), "changed\n"); git("-C", c, "add", "a.txt") },
      "staged then reverted in the work tree" => lambda do |c|
        File.write(File.join(c, "a.txt"), "changed\n")
        git("-C", c, "add", "a.txt")
        File.write(File.join(c, "a.txt"), "one\ntwo\n")
      end,
      "tracked deletion" => ->(c) { File.delete(File.join(c, "a.txt")) },
      "staged deletion" => ->(c) { git("-C", c, "rm", "-q", "a.txt") },
      "untracked file" => ->(c) { File.write(File.join(c, "new.txt"), "x") },
      "untracked name with a space and a newline" => ->(c) { File.write(File.join(c, "odd name\nhere"), "x") },
      "untracked file in a new directory" => ->(c) { FileUtils.mkdir_p(File.join(c, "d", "e")); File.write(File.join(c, "d", "e", "f"), "x") },
      "staged addition" => ->(c) { File.write(File.join(c, "new.txt"), "x"); git("-C", c, "add", "new.txt") },
      "intent to add" => ->(c) { File.write(File.join(c, "new.txt"), "x"); git("-C", c, "add", "-N", "new.txt") },
      "edited tracked file matching an ignore rule" => ->(c) { File.write(File.join(c, "keep.log"), "changed\n") },
      "executable bit" => ->(c) { File.chmod(0o755, File.join(c, "tool.sh")) },
      "conflict stages" => ->(c) { conflict(c) }
    }
    cases.each do |name, change|
      [false, true].each do |with_commits|
        c = clone
        commit(c, "agent work") if with_commits
        change.call(c)
        assert dirty?(c), "#{name} (with commits: #{with_commits})"
      end
    end
  end

  def test_exclude_and_interpretation_settings_are_honored
    c = clone
    File.write(File.join(c, ".git", "info", "exclude"), "scratch.txt\n")
    File.write(File.join(c, "scratch.txt"), "x")
    refute dirty?(c), "info/exclude is honored"

    git("-C", c, "config", "core.filemode", "false")
    File.chmod(0o755, File.join(c, "a.txt"))
    refute dirty?(c), "core.filemode=false is honored"

    # checked out with CRLF, then touched so git must rehash the content
    git("-C", c, "config", "core.autocrlf", "true")
    File.delete(File.join(c, "a.txt"))
    git("-C", c, "checkout", "--", "a.txt")
    assert_equal "one\r\ntwo\r\n", File.binread(File.join(c, "a.txt"))
    File.utime(Time.now + 5, Time.now + 5, File.join(c, "a.txt"))
    refute dirty?(c), "core.autocrlf is honored"
    git("-C", c, "config", "--unset", "core.autocrlf")
    assert dirty?(c), "without autocrlf, CRLF is a change"
  end

  def test_split_index
    c = clone
    git("-C", c, "update-index", "--split-index")
    refute_empty Dir.glob(File.join(c, ".git", "sharedindex.*"))
    refute dirty?(c)
    File.write(File.join(c, "a.txt"), "changed\n")
    assert dirty?(c)
  end

  def test_leaves_the_clone_untouched
    c = clone
    git("-C", c, "update-index", "--split-index")
    File.write(File.join(c, "a.txt"), "changed\n")
    git("-C", c, "add", "a.txt")
    File.write(File.join(c, "new.txt"), "x")
    before = snapshot(c)
    assert dirty?(c)
    assert_equal before, snapshot(c)

    c = clone
    before = snapshot(c)
    refute dirty?(c)
    assert_equal before, snapshot(c)
  end

  def test_runs_no_clone_config_hooks_or_helpers
    c = clone
    hooks = File.join(c, ".git", "hooks")
    %w[post-index-change pre-commit post-checkout reference-transaction fsmonitor-watchman].each do |name|
      FileUtils.cp(@hook, File.join(hooks, name))
    end
    File.write(File.join(c, ".gitattributes"), "*.txt diff=evil\n")
    { "core.fsmonitor" => @hook, "core.hooksPath" => hooks, "diff.external" => @hook,
      "diff.evil.textconv" => @hook, "diff.evil.command" => @hook }.each do |k, v|
      git("-C", c, "config", k, v)
    end
    git("-C", c, "add", ".gitattributes")
    git("-C", c, "commit", "-q", "-m", "attrs")
    assert_unsafe_runs_canary { system("git", "-C", c, "status", "--short", in: File::NULL, out: File::NULL, err: File::NULL) }

    refute safe_dirty?(c)
    File.write(File.join(c, "a.txt"), "changed\n")
    assert safe_dirty?(c)
    git("-C", c, "add", "a.txt") # plain git fires the canary here
    assert safe_dirty?(c)
  end

  # an fsmonitor that answers "nothing changed" makes plain git miss edits;
  # its state left in the index must not do the same to the inspector
  def test_ignores_fsmonitor_state_in_the_index
    c = clone
    monitor = File.join(@tmp, "monitor.sh")
    File.write(monitor, "#!/bin/sh\ntouch #{@canary}\nprintf 'token\\0'\n")
    File.chmod(0o755, monitor)
    git("-C", c, "config", "core.fsmonitor", monitor)
    system("git", "-C", c, "status", "--short", in: File::NULL, out: File::NULL, err: File::NULL)
    File.write(File.join(c, "a.txt"), "one\ntwo\nthree\n")
    plain, = Open3.capture2("git", "-C", c, "status", "--porcelain")
    FileUtils.rm_f(@canary)

    assert dirty?(c), "fsmonitor-valid index bits hid an edit (plain git saw: #{plain.inspect})"
    refute File.exist?(@canary)
  end

  def test_filters_and_includes_are_errors_not_guesses
    poisons = {
      "clean filter" => lambda do |c|
        File.write(File.join(c, ".gitattributes"), "* filter=evil\n")
        git("-C", c, "config", "filter.evil.clean", @hook)
      end,
      "process filter" => lambda do |c|
        File.write(File.join(c, ".gitattributes"), "* filter=evil\n")
        git("-C", c, "config", "filter.evil.process", @hook)
      end,
      "include" => lambda do |c|
        File.write(File.join(@tmp, "inc"), "[core]\n\tfsmonitor = #{@hook}\n")
        git("-C", c, "config", "include.path", File.join(@tmp, "inc"))
      end,
      "includeIf" => lambda do |c|
        File.write(File.join(@tmp, "inc"), "[core]\n\tfsmonitor = #{@hook}\n")
        git("-C", c, "config", "includeIf.gitdir:/.path", File.join(@tmp, "inc"))
      end,
      "attributesFile" => ->(c) { git("-C", c, "config", "core.attributesFile", File.join(@tmp, "attrs")) },
      "excludesFile" => ->(c) { git("-C", c, "config", "core.excludesFile", File.join(@tmp, "excl")) }
    }
    poisons.each do |name, poison|
      c = clone
      poison.call(c)
      if name != "attributesFile" && name != "excludesFile"
        assert_unsafe_runs_canary(name) do
          File.write(File.join(c, "a.txt"), "changed\n")
          system("git", "-C", c, "add", "a.txt", in: File::NULL, out: File::NULL, err: File::NULL)
          system("git", "-C", c, "status", "--short", in: File::NULL, out: File::NULL, err: File::NULL)
        end
      end
      err = assert_raises(Shotgun::Error, name) { dirty?(c) }
      assert_match(/cannot check the workspace/, err.message)
      refute File.exist?(@canary), "#{name} ran"
    end
  end

  def test_core_worktree_does_not_redirect_the_check
    c = clone
    elsewhere = File.join(@tmp, "elsewhere")
    FileUtils.mkdir_p(elsewhere)
    File.write(File.join(elsewhere, "secret"), "x")
    git("-C", c, "config", "core.worktree", elsewhere)
    plain, = Open3.capture2("git", "-C", c, "status", "--porcelain")
    assert_includes plain, "secret", "the redirect works for plain git"

    refute dirty?(c), "the real work tree is clean"
    File.write(File.join(c, "new.txt"), "x")
    assert dirty?(c), "the real work tree is dirty"
  end

  def test_nested_repositories_are_not_entered
    c = clone
    nested = File.join(c, "nested")
    git("init", "-q", "-b", "master", nested)
    git("-C", c, "config", "advice.addEmbeddedRepo", "false")
    commit(nested, "inner")
    git("-C", nested, "config", "core.fsmonitor", @hook)
    assert_unsafe_runs_canary { system("git", "-C", nested, "status", "--short", in: File::NULL, out: File::NULL, err: File::NULL) }
    assert safe_dirty?(c), "an untracked nested repo is untracked work"

    git("-C", c, "add", "nested")
    git("-C", c, "commit", "-q", "-m", "gitlink")
    File.write(File.join(nested, "inner.txt"), "dirty inside")
    refute safe_dirty?(c), "nested work tree dirtiness is out of scope"

    commit(nested, "inner 2") # plain git in nested fires the canary
    refute safe_dirty?(c), "an unstaged gitlink move is nested state"
    git("-C", c, "add", "nested")
    assert safe_dirty?(c), "a staged gitlink update is top-level work"
  end

  def test_unreliable_inspection_raises
    broken = {
      "corrupt index" => ->(c) { File.write(File.join(c, ".git", "index"), "garbage") },
      "unreadable index" => ->(c) { File.chmod(0o000, File.join(c, ".git", "index")) },
      "fifo index" => ->(c) { File.delete(File.join(c, ".git", "index")); File.mkfifo(File.join(c, ".git", "index")) },
      "fifo ref" => ->(c) { File.mkfifo(File.join(c, ".git", "refs", "heads", "pipe")) },
      "missing HEAD" => ->(c) { File.delete(File.join(c, ".git", "HEAD")) },
      "missing objects" => ->(c) { FileUtils.rm_rf(Dir.glob(File.join(c, ".git", "objects", "??"))) },
      "config.worktree" => ->(c) { File.write(File.join(c, ".git", "config.worktree"), "") },
      "worktreeConfig extension" => ->(c) { git("-C", c, "config", "extensions.worktreeConfig", "true") },
      "malformed config" => ->(c) { File.write(File.join(c, ".git", "config"), "[core\n") },
      "bad allowlisted value" => ->(c) { git("-C", c, "config", "core.filemode", "sometimes") },
      "assume-unchanged" => ->(c) { git("-C", c, "update-index", "--assume-unchanged", "a.txt") },
      "skip-worktree" => ->(c) { git("-C", c, "update-index", "--skip-worktree", "a.txt") },
      "no .git" => ->(c) { FileUtils.rm_rf(File.join(c, ".git")) }
    }
    broken.each do |name, breaker|
      c = clone
      breaker.call(c)
      assert_raises(Shotgun::Error, name) { dirty?(c) }
    end
  end

  def test_wrapper_and_git_failures_raise
    c = clone
    fake = File.join(@tmp, "fakebin")
    FileUtils.mkdir_p(fake)
    File.write(File.join(fake, "git"), "#!/bin/sh\necho boom >&2\nexit 1\n")
    File.write(File.join(fake, "chatty"), "#!/bin/sh\necho maybe\n")
    File.chmod(0o755, File.join(fake, "git"))
    File.chmod(0o755, File.join(fake, "chatty"))
    sh_dir = File.dirname(IO.popen(["sh", "-c", "command -v env"], &:read).strip)

    err = assert_raises(Shotgun::Error) { dirty?(c, wrap: [File.join(@tmp, "no-such-podman")]) }
    assert_match(/cannot check the workspace/, err.message)
    assert_raises(Shotgun::Error) { dirty?(c, wrap: ["env", "PATH=#{fake}:#{sh_dir}"]) }
    assert_raises(Shotgun::Error) { dirty?(c, wrap: ["env", "PATH=/nonexistent"]) }
    err = assert_raises(Shotgun::Error) { dirty?(c, wrap: [File.join(fake, "chatty")]) }
    assert_match(/unexpected output/, err.message)
  end

  private

  def dirty?(clone, wrap: [])
    ENV["TMPDIR"] = @scratch
    Shotgun::WorkspaceStatus.dirty?(clone, wrap: wrap)
  ensure
    ENV["TMPDIR"] = @tmpdir_was
    assert_empty Dir.children(@scratch), "the inspector left temp files behind"
  end

  # dirty? with the canary cleared first (the test's own plain git may have
  # fired it) and checked after
  def safe_dirty?(clone)
    FileUtils.rm_f(@canary)
    result = dirty?(clone)
    refute File.exist?(@canary), "inspection ran the clone's hooks, helpers or nested config"
    result
  end

  def clone
    @n = (@n || 0) + 1
    dir = File.join(@tmp, "clone#{@n}")
    git("clone", "-q", "--no-hardlinks", @host, dir)
    git("-C", dir, "switch", "-q", "-c", "shotgun/x")
    dir
  end

  def git(*args)
    system(*GIT, *args, exception: true, in: File::NULL, out: File::NULL, err: File::NULL)
  end

  def commit(dir, message)
    git("-C", dir, "commit", "-q", "--allow-empty", "-m", message)
  end

  # leaves a.txt with unmerged stages 1-3
  def conflict(c)
    git("-C", c, "switch", "-q", "-c", "side")
    File.write(File.join(c, "a.txt"), "side\n")
    git("-C", c, "commit", "-q", "-am", "side")
    git("-C", c, "switch", "-q", "-")
    File.write(File.join(c, "a.txt"), "main\n")
    git("-C", c, "commit", "-q", "-am", "main")
    system(*GIT, "-C", c, "merge", "-q", "side", out: File::NULL, err: File::NULL)
    stages = IO.popen(["git", "-C", c, "ls-files", "-u"], &:read)
    raise "no conflict" if stages.empty?
  end

  def assert_unsafe_runs_canary(what = "canary")
    FileUtils.rm_f(@canary)
    yield
    assert File.exist?(@canary), "#{what}: sanity check, plain git runs it"
    FileUtils.rm_f(@canary)
  end

  def snapshot(dir)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).sort.to_h do |rel|
      path = File.join(dir, rel)
      st = File.lstat(path)
      [rel, [st.mode, st.file? ? Digest::SHA256.file(path).hexdigest : nil]]
    end
  end
end
