require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"

class Shotgun::RunIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def test_repo_profile_runs_and_jails
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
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

  # no capability, none to gain: a setuid-root program gives dev nothing
  def test_repo_profile_has_no_privileges_to_gain
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      script = "grep -E '^(NoNewPrivs|Cap(Prm|Eff|Bnd|Amb)):' /proc/self/status; " \
               "unshare -Ur id -u; bwrap --ro-bind / / --dev /dev --unshare-all echo bwrap-ok"
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^NoNewPrivs:\s+1$/, out)
      assert_equal 4, out.scan(/^Cap\w+:\s+0+$/).size, out
      # unprivileged user namespaces, which the agents' own sandboxes use
      assert_match(/^0$/, out)
      assert_match(/^bwrap-ok$/, out)
    end
  end

  # the nested engine's id-mapping tools, and nothing else
  def test_image_has_no_other_setuid_program
    out, err, status = Open3.capture3("podman", "run", "--rm", "--user", "0", "--entrypoint", "find",
                                      Shotgun::Launch::DEFAULT_IMAGE, "/", "-xdev", "-type", "f", "-perm", "/6000")
    assert_equal 0, status.exitstatus, err
    assert_equal %w[/usr/bin/newgidmap /usr/bin/newuidmap], out.split.sort
  end

  def test_image_ships_the_agent_as_its_default_command
    out, err, status = Open3.capture3("podman", "image", "inspect", "--format", "{{json .Config.Cmd}}", Shotgun::Launch::DEFAULT_IMAGE)
    assert_equal 0, status.exitstatus, err
    assert_equal %(["pi"]), out.strip
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      out, err, status = Open3.capture3(exe, dir, "pi", "--version")
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^\d+\.\d+\.\d+$/, out + err) # pi prints its version on stderr
    end
  end

  def test_git_works_in_a_linked_worktree
    Dir.mktmpdir do |tmp|
      main = File.join(tmp, "client")
      wt = File.join(tmp, "client-feature")
      sandbox_repo(main)
      sandbox_repo(wt)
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
      sandbox_repo(main)
      sandbox_repo(wt)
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

  # host `git status` recurses into submodules, so a submodule's git dir,
  # nested ones included, is guarded like the top-level one
  def test_submodule_hooks_and_config_are_read_only
    Dir.mktmpdir do |tmp|
      main = sandbox_repo(File.join(tmp, "client"))
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "protocol.file.allow=always"]
      %w[deep sub].each do |name|
        system(*git, "init", "-q", "-b", "main", File.join(tmp, name), exception: true)
        system(*git, "-C", File.join(tmp, name), "commit", "-q", "--allow-empty", "-m", name, exception: true)
      end
      system(*git, "-C", File.join(tmp, "sub"), "submodule", "add", "-q", File.join(tmp, "deep"), "deep", exception: true)
      system(*git, "-C", File.join(tmp, "sub"), "commit", "-q", "-m", "deep", exception: true)
      system(*git, "init", "-q", "-b", "main", main, exception: true)
      system(*git, "-C", main, "submodule", "add", "-q", File.join(tmp, "sub"), "libs/sub", exception: true)
      system(*git, "-C", main, "submodule", "update", "-q", "--init", "--recursive", exception: true)
      system(*git, "-C", main, "commit", "-q", "-m", "init", exception: true)
      mods = File.join(main, ".git", "modules", "libs", "sub")
      assert File.directory?(File.join(mods, "modules", "deep")), "nested submodule git dir exists"

      script = <<~SH
        cd /workspace/libs/sub || exit 9
        git -c user.name=t -c user.email=t@t commit -q --allow-empty -m inside || exit 10
        for d in /workspace/.git/modules/libs/sub /workspace/.git/modules/libs/sub/modules/deep; do
          touch $d/hooks/post-index-change 2>/dev/null && exit 11
          echo x >> $d/config 2>/dev/null && exit 12
        done
        git config core.fsmonitor 'touch /tmp/pwned' 2>/dev/null && exit 13
        git -C deep config core.fsmonitor 'touch /tmp/pwned' 2>/dev/null && exit 14
        exit 0
      SH
      out, err, status = Open3.capture3(exe, "run", main, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      [mods, File.join(mods, "modules", "deep")].each do |dir|
        config, = Open3.capture2("git", "config", "--file", File.join(dir, "config"), "--list")
        refute_match(/fsmonitor/, config)
        refute File.exist?(File.join(dir, "hooks", "post-index-change"))
      end
      log, = Open3.capture2("git", "-C", File.join(main, "libs", "sub"), "log", "-1", "--format=%s")
      assert_equal "inside", log.strip
    end
  end

  # git = true: the host checkout is read-only at /host and the agent commits
  # in its own clone on shotgun/<id>, in a volume that outlives the container
  def test_git_mode_commits_land_in_the_session_volume_only
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      repo = sandbox_repo(File.join(tmp, "client"))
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
      out, err, status = Open3.capture3({"HOME" => home, **podman_engine_env}, exe, "--yolo", repo, "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err

      record = JSON.parse(File.read(Dir.glob(File.join(Shotgun::Session.dir(repo, home: home), "*.json")).first))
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
    end
  end

  # The container must not outlive shotgun when its terminal goes away:
  # HUP or TERM to the whole process group, as a closing pane delivers it.
  %w[HUP TERM].each do |sig|
    define_method("test_#{sig.downcase}_to_the_process_group_stops_the_container") do
      Dir.mktmpdir do |dir|
        sandbox_repo(dir)
        pid = Process.spawn(exe, "run", dir, "--", "sleep", "300", pgroup: true,
                            in: File::NULL, out: File::NULL, err: File::NULL)
        begin
          assert eventually { !running_shotgun_containers.empty? }, "container never started"
          Process.kill(sig, -pid)
          Process.wait(pid)
          assert eventually { running_shotgun_containers.empty? }, "container still running after #{sig}"
        ensure
          running_shotgun_containers.each { |n| system("podman", "rm", "-f", n, out: File::NULL, err: File::NULL) }
        end
      end
    end
  end

  def test_parallel_sessions_get_distinct_container_names
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      pids = 2.times.map do
        Process.spawn(exe, "run", dir, "--", "sleep", "20", pgroup: true,
                      in: File::NULL, out: File::NULL, err: File::NULL)
      end
      begin
        assert eventually { running_shotgun_containers.size == 2 }, "expected two containers"
        assert_equal 2, running_shotgun_containers.uniq.size
      ensure
        pids.each { |p| Process.kill("TERM", -p) rescue nil }
        pids.each { |p| Process.wait(p) rescue nil }
        running_shotgun_containers.each { |n| system("podman", "rm", "-f", n, out: File::NULL, err: File::NULL) }
      end
    end
  end

  private

  def running_shotgun_containers
    IO.popen(["podman", "ps", "--filter", "name=^shotgun-", "--format", "{{.Names}}"], &:read).split
  end

  def eventually(seconds = 30)
    (seconds * 4).times { return true if yield || sleep(0.25) && false }
    false
  end
end
