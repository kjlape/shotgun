require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  # The machine-readable lifecycle through the CLI: --session-id, --events,
  # exit codes, `shotgun sessions` and `shotgun stop|kill`. A fake podman on
  # PATH stands in for the engine: it logs every call, writes the --cidfile,
  # exits with $FAKE_STATUS (or blocks until stopped), and reports the ids in
  # $FAKE_DIR/running as running.
  class CliLifecycleTest < Minitest::Test
    FAKE = <<~'SH'
      #!/bin/sh
      echo "$*" >> "$FAKE_DIR/log"
      case "$1" in
        --version|image) exit 0 ;;
        run)
          [ "$2" = "-d" ] && exit 0 # the egress proxy
          while [ $# -gt 0 ]; do
            [ "$1" = "--cidfile" ] && printf 'c0ffee00c0ffee00\n' > "$2"
            shift
          done
          : > "$FAKE_DIR/started"
          if [ -n "$FAKE_BLOCK" ]; then
            while [ ! -e "$FAKE_DIR/stopped" ]; do sleep 0.05; done
            exit 143
          fi
          exit "${FAKE_STATUS:-0}" ;;
        ps)
          if [ "$2" = "-q" ]; then
            id="${4#label=shotgun.session=}"
            grep -qx "$id" "$FAKE_DIR/running" 2>/dev/null && echo c0ffee00c0ffee00
            exit 0
          fi
          cat "$FAKE_DIR/running" 2>/dev/null; exit 0 ;;
        stop|kill) : > "$FAKE_DIR/stopped"; : > "$FAKE_DIR/running"; exit 0 ;;
        network)
          case "$2" in
            create) while [ ! -e "$FAKE_DIR/go" ]; do sleep 0.05; done ;;
            inspect) echo "10.89.7.0/24" ;;
          esac
          exit 0 ;;
        logs) echo "shotgun-egress: listening"; exit 0 ;;
        container) echo true; exit 0 ;;
        *) exit 0 ;;
      esac
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @fake = File.join(@tmp, "fake")
      @events = File.join(@tmp, "events.jsonl")
      FileUtils.mkdir_p([@home, @repo, @fake])
      File.write(File.join(@repo, ".env"), "SECRET=1\n")
      bin = File.join(@fake, "podman")
      File.write(bin, FAKE)
      File.chmod(0o755, bin)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_events_report_launch_started_and_exit_and_the_agent_status_passes_through
      out, err, status = Open3.capture3(env("FAKE_STATUS" => "7"), exe, "--headless", "--session-id", "run-1",
                                        "--events", @events, @repo, "--", "sh", "-c", "exit 7")
      assert_equal 7, status.exitstatus, err
      assert_match(/^session: run-1$/, out)
      launch, started, ended = events
      assert_equal %w[launch started exit], events.map { |e| e["event"] }
      assert(events.all? { |e| e["session_id"] == "run-1" && e["schema"] == 1 && e["time"] })

      assert_equal @repo, launch["repo"]
      assert_equal false, launch["git"]
      assert_equal "repo", launch["profile"]
      assert_equal "pi", launch["agent"]
      assert_equal Shotgun::Launch::DEFAULT_IMAGE, launch["image"]
      assert_match(/\Ashotgun-\h{8}\z/, launch["container"])
      assert_equal Shotgun::Slug.state_volume(@repo), launch["state_volume"]
      assert_equal({"enabled" => false, "source" => nil, "network" => nil, "hosts" => []}, launch["egress"])
      assert_equal 1, launch["masked"]
      assert_equal [".env"], launch["masked_paths"]
      assert_includes launch["mounts"], {"type" => "bind", "source" => @repo, "target" => "/workspace", "mode" => "rw"}
      refute(launch["mounts"].any? { |m| m["target"] == "/workspace/.env" }, "overlays are counted, not listed")
      assert_kind_of Integer, launch["pid"]
      assert_nil launch["volume"]
      assert_nil launch["branch"]

      assert_equal launch["container"], started["container"]
      assert_equal "c0ffee00c0ffee00", started["container_id"]
      assert_equal 7, ended["exit_code"]
      assert_equal "agent_exited", ended["reason"]
      assert_equal 7, ended["agent_exit_status"]
      assert_equal "c0ffee00c0ffee00", ended["container_id"]

      run = log.find { |l| l.start_with?("run ") }
      assert_includes run, "--name #{launch["container"]}"
      assert_includes run, "--cidfile "
      assert_includes run, "--label shotgun.session=run-1"

      dir = Shotgun::Session.dir(@repo, home: @home)
      record = JSON.parse(File.read(File.join(dir, "run-1.json")))
      assert_equal launch.except("event", "schema", "time", "session_id"), record
      assert_equal ended.except("event", "schema", "time", "session_id"),
                   JSON.parse(File.read(File.join(dir, "run-1.exit")))
    end

    def test_podman_failing_is_exit_3_launch_failed
      _out, err, status = Open3.capture3(env("FAKE_STATUS" => "125"), exe, "--session-id", "run-1",
                                         "--events", @events, @repo)
      assert_equal 3, status.exitstatus, err
      ended = events.last
      assert_equal "launch_failed", ended["reason"]
      assert_equal 3, ended["exit_code"]
      assert_nil ended["agent_exit_status"]
      assert_match(/125/, ended["message"])
    end

    def test_a_duplicate_session_id_is_refused_in_any_repo
      _out, err, status = Open3.capture3(env, exe, "--session-id", "run-1", @repo)
      assert_equal 0, status.exitstatus, err
      other = File.join(@tmp, "other")
      FileUtils.mkdir_p(other)
      [@repo, other].each do |repo|
        File.delete(@events) if File.exist?(@events)
        out, err, status = Open3.capture3(env, exe, "--session-id", "run-1", "--events", @events, repo)
        assert_equal 2, status.exitstatus, err
        assert_empty out
        assert_match(/session id run-1 is already in use/, err)
        assert_equal ["exit"], events.map { |e| e["event"] }
        assert_equal({"session_id" => "run-1", "exit_code" => 2, "reason" => "refused", "agent_exit_status" => nil},
                     events.last.slice("session_id", "exit_code", "reason", "agent_exit_status"))
      end
      assert_equal 1, log.count { |l| l.start_with?("run ") }, "a refused launch never reaches podman run"
      assert_empty Dir.glob(File.join(Shotgun::Session.dir(other, home: @home), "*"))
    end

    def test_malformed_ids_and_events_inside_the_repo_are_refused
      _out, err, status = Open3.capture3(env, exe, "--session-id", "../etc", "--events", @events, @repo)
      assert_equal 2, status.exitstatus
      assert_match(/invalid session id/, err)
      assert_equal "refused", events.last["reason"]

      inside = File.join(@repo, "events.jsonl")
      _out, err, status = Open3.capture3(env, exe, "--events", inside, @repo)
      assert_equal 2, status.exitstatus
      assert_match(/inside the repo/, err)
      refute File.exist?(inside)
      refute(log.any? { |l| l.start_with?("run ") })
    end

    def test_headless_approval_required_is_75_with_the_requests
      File.write(File.join(@repo, ".pi-sandbox"), %(profile = "compose"\n))
      _out, err, status = Open3.capture3(env, exe, "--headless", "--session-id", "run-1", "--events", @events, @repo)
      assert_equal 75, status.exitstatus, err
      ended = events.last
      # blocked on a human (StateBroker's vocabulary), then the exit
      assert_equal %w[state exit], events.map { |e| e["event"] }
      assert_equal "approval_required", ended["reason"]
      assert_equal "request_not_approved", ended["approval"]
      assert(ended["requests"].any? { |r| r.include?("profile: compose") })
      refute File.exist?(File.join(Shotgun::Session.dir(@repo, home: @home), "run-1.json")),
             "nothing is written before approval"
    end

    def test_a_caller_id_names_the_git_session_volume_branch_and_listing
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", @repo, exception: true)
      system(*git, "-C", @repo, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
      File.write(File.join(@repo, ".pi-sandbox"), "git = true\n")
      _out, err, status = Open3.capture3(env("SHOTGUN_NO_LAUNCH" => "1"), exe, "--yolo", "--session-id", "job-7",
                                         "--events", @events, @repo)
      assert_equal 0, status.exitstatus, err
      volume = "#{Shotgun::Slug.state_volume(@repo)}-job-7"
      assert_match(/ #{Regexp.escape(volume)}:\/workspace /, err)
      assert_includes err, "-c\\ shotgun/job-7\\ "
      launch = events.first
      assert_equal volume, launch["volume"]
      assert_equal "shotgun/job-7", launch["branch"]
      assert_equal "dry_run", events.last["reason"]

      out, err, status = Open3.capture3(env, exe, "sessions", @repo, "--json")
      assert_equal 0, status.exitstatus, err
      listed = JSON.parse(out)
      assert_equal ["job-7"], listed.map { |s| s["id"] }
      assert_equal volume, listed.first["volume"]
      assert_equal "shotgun/job-7", listed.first["branch"]
      assert_equal "ended", listed.first["state"]
      assert_equal "dry_run", listed.first["exit"]["reason"]
    end

    def test_sessions_lists_states_for_one_repo_or_all
      dir = Shotgun::Session.dir(@repo, home: @home)
      claim = ->(id, **extra) { Shotgun::Session.claim(dir, Shotgun::Session.workspace_record(@repo, id: id).merge(extra)) }
      claim.call("live", "pid" => dead_pid, "profile" => "repo", "agent" => "pi")
      claim.call("done", "pid" => dead_pid)
      Shotgun::Lifecycle.write_exit(dir, "done", Shotgun::Lifecycle.exit_record(code: 0, reason: "agent_exited", agent_status: 0))
      claim.call("booting", "pid" => Process.pid)
      claim.call("lost", "pid" => dead_pid)
      other = File.join(@tmp, "other")
      Shotgun::Session.claim(Shotgun::Session.dir(other, home: @home), Shotgun::Session.workspace_record(other, id: "elsewhere"))
      File.write(File.join(@fake, "running"), "live\n")

      out, err, status = Open3.capture3(env, exe, "sessions", @repo, "--json")
      assert_equal 0, status.exitstatus, err
      states = JSON.parse(out).to_h { |s| [s["id"], s["state"]] }
      assert_equal({"live" => "running", "done" => "ended", "booting" => "starting", "lost" => "ended"}, states)
      assert_equal "agent_exited", JSON.parse(out).find { |s| s["id"] == "done" }["exit"]["reason"]

      out, err, status = Open3.capture3(env, exe, "sessions")
      assert_equal 0, status.exitstatus, err
      assert_match(/\AID +STATE +MODE +PROFILE +BACKEND +AGENT +EXIT +STARTED +REPO$/, out)
      assert_match(/^live +running +- +repo +podman +pi /, out)
      assert_match(/^done +ended .* agent_exited 0 /, out)
      assert_match(/^elsewhere .*#{Regexp.escape(other)}$/, out)

      assert_equal "no sessions\n", Open3.capture3(env, exe, "sessions", File.join(@tmp, "none"))[0]
      assert_equal 2, Open3.capture3(env, exe, "sessions", "a", "b")[2].exitstatus
    end

    def test_stop_ends_a_session_whose_launcher_is_gone_and_cleans_up_after_it
      %w[stop kill].each do |mode|
        id = "orphan-#{mode}"
        dir = Shotgun::Session.dir(@repo, home: @home)
        network = "shotgun-egress-#{mode}"
        Shotgun::Session.claim(dir, Shotgun::Session.workspace_record(@repo, id: id)
                                                    .merge("pid" => dead_pid, "egress" => {"network" => network}))
        File.write(File.join(@fake, "running"), "#{id}\n")
        out, err, status = Open3.capture3(env, exe, mode, id)
        assert_equal 0, status.exitstatus, err
        assert_equal "#{mode == "kill" ? "killed" : "stopped"} session #{id}\n", out
        signal = mode == "kill" ? "kill --signal KILL c0ffee00c0ffee00" : "stop --time 5 c0ffee00c0ffee00"
        assert_includes log, signal
        assert_includes log, "rm -f --time 0 #{network}"
        assert_includes log, "network rm -f #{network}"
        assert_includes log, "secret rm shotgun-signing-#{id}", "its signing key copy, if it had one"
        exit = Shotgun::Lifecycle.read_exit(dir, id)
        assert_equal(mode == "kill" ? "killed" : "stopped", exit["reason"])
        assert_nil exit["exit_code"]
        assert_equal "c0ffee00c0ffee00", exit["container_id"], "the container it stopped"
        assert_equal true, exit["launcher_gone"]
        refute Shotgun::Clean.never_started?(exit)

        out, _err, status = Open3.capture3(env, exe, mode, id)
        assert_equal 0, status.exitstatus
        assert_equal "session #{id} already ended\n", out
      end
    end

    # The container is signalled but the launcher, still alive, hasn't
    # recorded the end within the wait (shortened here): it still will, so
    # stop leaves its egress, state dir and exit record to it.
    def test_stop_leaves_a_live_launchers_cleanup_and_exit_record_to_it
      launcher = Process.spawn("sleep", "30")
      id = "slow-1"
      dir = Shotgun::Session.dir(@repo, home: @home)
      network = "shotgun-egress-slow"
      Shotgun::Session.claim(dir, Shotgun::Session.workspace_record(@repo, id: id)
                                                  .merge("pid" => launcher, "egress" => {"network" => network}))
      File.write(File.join(@fake, "running"), "#{id}\n")
      out, err, status = Open3.capture3(env, RbConfig.ruby, "-e", <<~RUBY, "stop", id)
        require #{File.expand_path("../../lib/shotgun", __dir__).inspect}
        Shotgun::Lifecycle.send(:remove_const, :LAUNCHER_WAIT)
        Shotgun::Lifecycle::LAUNCHER_WAIT = 1
        load #{exe.inspect}
      RUBY
      assert_equal 0, status.exitstatus, err
      assert_equal "stop requested: session #{id} was signalled; its launcher has not recorded the end yet\n", out
      assert_includes log, "stop --time 5 c0ffee00c0ffee00"
      refute(log.any? { |l| l.include?(network) }, "the live launcher removes its own egress")
      refute(log.any? { |l| l.start_with?("secret") }, "and its own signing key copy")
      assert_nil Shotgun::Lifecycle.read_exit(dir, id), "the launcher writes the real exit record"
    ensure
      if launcher
        Process.kill("KILL", launcher)
        Process.wait(launcher)
      end
    end

    def test_stop_refuses_unknown_and_malformed_ids
      _out, err, status = Open3.capture3(env, exe, "stop", "nope")
      assert_equal 2, status.exitstatus
      assert_match(/no session nope/, err)
      _out, err, status = Open3.capture3(env, exe, "kill", "../x")
      assert_equal 2, status.exitstatus
      assert_match(/invalid session id/, err)
      assert_equal 2, Open3.capture3(env, exe, "stop")[2].exitstatus
    end

    # Another shotgun process stops a live launch: the launcher reports
    # "stopped" with the agent's status and cleans up as on any exit.
    def test_stop_a_session_running_under_another_launcher
      launcher = spawn_launch(env("FAKE_BLOCK" => "1"), "--session-id", "live-1", "--events", @events, @repo)
      assert wait_for { File.exist?(File.join(@fake, "started")) }, "the fake container never started"
      File.write(File.join(@fake, "running"), "live-1\n")
      assert wait_for { events.any? { |e| e["event"] == "started" } }

      out, err, status = Open3.capture3(env, exe, "stop", "live-1")
      assert_equal 0, status.exitstatus, err
      assert_equal "stopped session live-1\n", out
      _, launched = Process.wait2(launcher)
      assert_equal 143, launched.exitstatus
      ended = events.last
      assert_equal "exit", ended["event"]
      assert_equal "stopped", ended["reason"]
      assert_equal 143, ended["agent_exit_status"]
    end

    # A stop that arrives while the launcher is still bringing up egress: the
    # container is never started, and the launcher still removes the proxy.
    def test_stop_before_the_container_starts
      launcher = spawn_launch(env, "--egress", "--session-id", "early", "--events", @events, @repo)
      assert wait_for { log.any? { |l| l.start_with?("network create") } }
      stopper = spawn_cli(env, "stop", "early")
      dir = Shotgun::Session.dir(@repo, home: @home)
      assert wait_for { File.exist?(File.join(dir, "early.stop")) }
      FileUtils.touch(File.join(@fake, "go"))
      _, launched = Process.wait2(launcher)
      _, stopped = Process.wait2(stopper)
      assert_equal 0, stopped.exitstatus
      assert_equal 143, launched.exitstatus
      refute(log.any? { |l| l.start_with?("run --name") }, "the container never started")
      assert(log.any? { |l| l.start_with?("network rm -f shotgun-egress-") })
      assert_equal "stopped", events.last["reason"]
      assert_nil events.last["agent_exit_status"]
    end

    def test_allow_profiles_refuses_a_detected_profile_outside_the_set_before_anything_runs
      File.write(File.join(@repo, "compose.yml"), "services: {}\n")
      _out, err, status = Open3.capture3(env, exe, "--headless", "--allow-profiles", "repo", "--session-id", "job-9",
                                         "--events", @events, @repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/shotgun: profile compose \(detected from compose.yml\) is not allowed by --allow-profiles repo/, err)
      assert_equal %w[exit], events.map { |e| e["event"] }
      ended = events.last
      assert_equal "refused", ended["reason"]
      assert_equal "profile_not_allowed", ended["refusal"]
      assert_equal "compose", ended["profile"]
      assert_equal %w[repo], ended["allowed_profiles"]
      assert_equal "job-9", ended["session_id"]
      refute File.exist?(File.join(@fake, "log")) && File.read(File.join(@fake, "log")).include?("run "), "podman never ran"
      assert_empty Shotgun::Session.records(Shotgun::Session.dir(@repo, home: @home)), "no session record"
    end

    def test_allow_profiles_refuses_a_pinned_profile_and_cannot_be_widened_by_a_second_flag
      File.write(File.join(@repo, ".pi-sandbox"), "profile = \"compose\"\n")
      _out, err, status = Open3.capture3(env, exe, "--allow-profiles=repo", "--allow-profiles", "repo,compose",
                                         "--events", @events, @repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/profile compose \(\.pi-sandbox pins it\) is not allowed by --allow-profiles repo;/, err)
      assert_equal "profile_not_allowed", events.last["refusal"]
    end

    def test_allow_profiles_lets_an_allowed_profile_launch_and_reports_the_set
      File.write(File.join(@repo, "compose.yml"), "services: {}\n")
      out, err, status = Open3.capture3(env("SHOTGUN_NO_LAUNCH" => "1"), exe, "--yolo", "--allow-profiles", "repo,compose",
                                        "--events", @events, @repo, "true")
      assert_equal 0, status.exitstatus, err
      assert_match(/^allowed profiles: repo, compose \(--allow-profiles\)$/, out)
      assert_equal %w[repo compose], events.first["allowed_profiles"]
      assert_equal "compose", events.first["profile"]
    end

    def test_allow_profiles_refuses_an_unknown_profile_name
      _out, err, status = Open3.capture3(env, exe, "--allow-profiles", "repo,docker", "--events", @events, @repo)
      assert_equal 2, status.exitstatus
      assert_match(/unknown profile "docker"/, err)
      assert_equal "refused", events.last["reason"]
      assert_nil events.last["refusal"]
    end

    def test_limit_flags_reach_the_summary_the_dry_run_argv_and_the_launch_event
      out, err, status = Open3.capture3(env("SHOTGUN_NO_LAUNCH" => "1"), exe, "--yolo", "--memory", "2g", "--cpus=1",
                                        "--pids-limit", "max", "--events", @events, @repo, "true")
      assert_equal 0, status.exitstatus, err
      assert_match(/^limits: memory 2g \(no swap\), cpus 1, pids unlimited \(memory from --memory; cpus from --cpus; pids from --pids-limit\)$/, out)
      assert_match(/would run: .*--memory 2g --memory-swap 2g --cpus 1 --pids-limit -1 -e #{Regexp.escape(["BASH_ENV=#{Shotgun::Limits::TOOL_OOM_BASH_ENV}"].shelljoin)} -w \/workspace/, err)
      limits = events.first["limits"]
      assert_equal "2g", limits["memory"]
      assert_equal 2 * 1024**3, limits["memory_bytes"]
      assert_equal 1.0, limits["cpus"]
      assert_nil limits["pids"]
    end

    def test_a_malformed_limit_flag_is_refused
      _out, err, status = Open3.capture3(env, exe, "--memory", "lots", "--events", @events, @repo)
      assert_equal 2, status.exitstatus
      assert_match(/--memory: expected a size like 512m or 8g/, err)
      assert_equal "refused", events.last["reason"]
    end

    private

    def env(extra = {})
      {"HOME" => @home, "FAKE_DIR" => @fake, "PATH" => "#{@fake}:#{ENV.fetch("PATH")}"}.merge(extra)
    end

    def events
      File.exist?(@events) ? File.readlines(@events).map { |l| JSON.parse(l) } : []
    end

    def log
      path = File.join(@fake, "log")
      File.exist?(path) ? File.readlines(path, chomp: true) : []
    end

    def dead_pid
      pid = Process.spawn("true")
      Process.wait(pid)
      pid
    end

    def spawn_launch(env, *args)
      spawn_cli(env, *args)
    end

    def spawn_cli(env, *args)
      Process.spawn(env, exe, *args, in: File::NULL, out: File::NULL, err: File::NULL)
    end

    def wait_for(seconds = 10)
      (seconds * 20).times do
        return true if yield

        sleep 0.05
      end
      false
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
