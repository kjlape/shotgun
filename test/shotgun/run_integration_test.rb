require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

class Shotgun::RunIntegrationTest < Minitest::Test
  def setup
    skip "set SHOTGUN_INTEGRATION=1 to run integration tests" unless ENV["SHOTGUN_INTEGRATION"]
    skip "podman not installed" unless system("podman", "--version", out: File::NULL, err: File::NULL)
  end

  def test_repo_profile_runs_and_jails
    Dir.mktmpdir do |dir|
      FileUtils.touch File.join(dir, "README.md")

      # container runs, mounts repo, prints
      out, err, status = Open3.capture3(exe, "run", dir, "--", "echo", "hello")
      assert_equal 0, status.exitstatus, err
      assert_match(/hello/, out)

      # repo visible inside
      out, _err, status = Open3.capture3(exe, "run", dir, "--", "test", "-f", "/workspace/README.md")
      assert_equal 0, status.exitstatus

      # host home is NOT visible inside
      out, _err, status = Open3.capture3(exe, "run", dir, "--", "ls", "/home/dev/.ssh")
      refute_equal 0, status.exitstatus

      # named volume exists
      out, _err, _status = Open3.capture3("podman", "volume", "ls", "--format", "{{.Name}}")
      assert_match(/#{Regexp.escape(Shotgun::Slug.state_volume(dir))}/, out)
    end
  end

  def test_image_ships_the_agent_as_its_default_command
    out, err, status = Open3.capture3("podman", "image", "inspect", "--format", "{{json .Config.Cmd}}", Shotgun::Launch::DEFAULT_IMAGE)
    assert_equal 0, status.exitstatus, err
    assert_equal %(["pi"]), out.strip
    Dir.mktmpdir do |dir|
      out, err, status = Open3.capture3(exe, dir, "pi", "--version")
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^\d+\.\d+\.\d+$/, out + err) # pi prints its version on stderr
    end
  end

  def test_git_works_in_a_linked_worktree
    Dir.mktmpdir do |tmp|
      main = File.join(tmp, "client")
      wt = File.join(tmp, "client-feature")
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t"]
      system(*git, "init", "-q", "-b", "main", main, exception: true)
      system(*git, "-C", main, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
      system(*git, "-C", main, "worktree", "add", "-q", wt, exception: true)

      script = "git status --short --branch && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m inside"
      out, err, status = Open3.capture3(exe, "run", wt, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/## client-feature/, out)
      log, = Open3.capture2("git", "-C", main, "log", "--format=%s", "client-feature")
      assert_equal %w[inside init], log.split
    end
  end

  # the agent can still commit, but can't plant hooks or config for host git,
  # nor move .git aside to plant a fresh one
  def test_git_hooks_and_config_are_read_only
    Dir.mktmpdir do |tmp|
      main = File.join(tmp, "client")
      wt = File.join(tmp, "client-feature")
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t"]
      system(*git, "init", "-q", "-b", "main", main, exception: true)
      system(*git, "-C", main, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
      system(*git, "-C", main, "worktree", "add", "-q", wt, exception: true)
      hooks = Dir.children(File.join(main, ".git", "hooks")).sort # the host's init template may add some

      { main => "/workspace/.git", wt => File.join(main, ".git") }.each do |repo, gitdir|
        script = <<~SH
          git -c user.name=t -c user.email=t@t commit -q --allow-empty -m inside || exit 10
          touch #{gitdir}/hooks/pre-commit 2>/dev/null && exit 11
          echo x >> #{gitdir}/config 2>/dev/null && exit 12
          git config core.fsmonitor 'touch /tmp/pwned' 2>/dev/null && exit 13
          mv /workspace/.git /workspace/.git-aside 2>/dev/null && exit 14
          exit 0
        SH
        out, err, status = Open3.capture3(exe, "run", repo, "--", "sh", "-c", script)
        assert_equal 0, status.exitstatus, "#{repo}: #{out}#{err}"
      end
      assert_equal hooks, Dir.children(File.join(main, ".git", "hooks")).sort
      config, = Open3.capture2("git", "-C", main, "config", "--list", "--local")
      refute_match(/fsmonitor/, config)
    end
  end

  private

  def exe
    File.expand_path("../../exe/shotgun", __dir__)
  end
end
