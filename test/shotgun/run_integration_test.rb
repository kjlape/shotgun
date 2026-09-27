require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"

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

  # git = true: the host checkout is read-only at /host and the agent commits
  # in its own clone on shotgun/<id>, in a volume that outlives the container
  def test_git_mode_commits_land_in_the_session_volume_only
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      repo = File.join(tmp, "client")
      FileUtils.mkdir_p(home)
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", repo, exception: true)
      File.write(File.join(repo, ".pi-sandbox"), "git = true\n")
      system(*git, "-C", repo, "add", ".pi-sandbox", exception: true)
      system(*git, "-C", repo, "commit", "-q", "-m", "init", exception: true)
      refs = IO.popen(["git", "-C", repo, "show-ref"], &:read)

      script = <<~SH
        touch /host/x 2>/dev/null && exit 10
        git -C /host commit -q --allow-empty -m x 2>/dev/null && exit 11
        test -f /workspace/.pi-sandbox || exit 12
        git commit -q --allow-empty -m agent || exit 13
        git rev-parse --abbrev-ref HEAD
      SH
      out, err, status = Open3.capture3({"HOME" => home}, exe, "--yolo", repo, "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err

      record = JSON.parse(File.read(Dir.glob(File.join(Shotgun::Session.dir(repo, home: home), "*.json")).first))
      begin
        assert_match(%r{^shotgun/#{record["id"]}$}, out)
        mountpoint, err, status = Open3.capture3("podman", "volume", "inspect", "--format", "{{.Mountpoint}}", record["volume"])
        assert_equal 0, status.exitstatus, err
        # the volume's parent dir belongs to a subordinate uid (mode 0700), so
        # the host user reaches the clone only inside podman's user namespace
        log, = Open3.capture2("podman", "unshare", "git", "--git-dir", File.join(mountpoint.strip, ".git"),
                              "log", "-1", "--format=%s", record["branch"])
        assert_equal "agent", log.strip
        assert_equal refs, IO.popen(["git", "-C", repo, "show-ref"], &:read), "host refs unchanged"
        refute File.exist?(File.join(repo, "x"))
      ensure
        system("podman", "volume", "rm", "-f", record["volume"], Shotgun::Slug.state_volume(repo),
               out: File::NULL, err: File::NULL)
      end
    end
  end

  private

  def exe
    File.expand_path("../../exe/shotgun", __dir__)
  end
end
