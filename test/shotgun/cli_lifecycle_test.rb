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
      assert_equal %w[exit], events.map { |e| e["event"] }
      assert_equal "approval_required", ended["reason"]
      assert_equal "request_not_approved", ended["approval"]
      assert(ended["requests"].any? { |r| r.include?("profile: compose") })
      refute File.exist?(File.join(Shotgun::Session.dir(@repo, home: @home), "run-1.json")),
             "nothing is written before approval"
    end

    def test_a_caller_id_names_the_git_session_volume_and_branch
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
