require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"
require_relative "../fake_herdr"

module Shotgun
  # The agent-state channel through the CLI (StateBroker). A fake podman on
  # PATH plays the sandbox: on `run` it finds the state dir mounted at
  # /opt/shotgun/state and writes $FAKE_REPORT's lines into its FIFO, the way
  # the in-sandbox reporter would, then exits.
  class CliStateTest < Minitest::Test
    FAKE = <<~'SH'
      #!/bin/sh
      echo "$*" >> "$FAKE_DIR/log"
      case "$1" in
        --version|image) exit 0 ;;
        run)
          dir=
          while [ $# -gt 0 ]; do
            case "$2" in *:/opt/shotgun/state:ro,z) dir="${2%%:*}" ;; esac
            shift
          done
          if [ -n "$dir" ]; then
            ls -la "$dir" > "$FAKE_DIR/statedir"
            [ -n "$FAKE_REPORT" ] && printf "$FAKE_REPORT" > "$dir/report"
            sleep 0.4
          fi
          exit 0 ;;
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
      bin = File.join(@fake, "podman")
      File.write(bin, FAKE)
      File.chmod(0o755, bin)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def state_dir(id)
      File.join(@home, ".local", "state", "shotgun", "agent-state", id)
    end

    def test_dry_run_with_events_mounts_the_session_state_dir_read_only
      out, err, status = Open3.capture3(env("SHOTGUN_NO_LAUNCH" => "1"), exe, "--session-id", "s-1",
                                        "--events", @events, @repo)
      assert status.success?, err
      assert_includes err, "-v #{state_dir("s-1")}:/opt/shotgun/state:ro,z"
      assert_includes err, "-e SHOTGUN_STATE\\=/opt/shotgun/state/shotgun-state"
      assert_match(/^agent status reports: on/, out)
      assert_match(%r{localhost/shotgun-agent:latest pi -e /opt/shotgun/state/pi-state.ts$}, err)
      refute File.exist?(state_dir("s-1")), "a dry run creates nothing"
    end

    def test_without_a_listener_nothing_is_mounted
      out, err, status = Open3.capture3(env("SHOTGUN_NO_LAUNCH" => "1"), exe, @repo)
      assert status.success?, err
      refute_includes err, "/opt/shotgun/state"
      refute_includes err, "SHOTGUN_STATE"
      refute_match(/agent status reports/, out)
      assert_match(%r{localhost/shotgun-agent:latest$}, err, "pi runs the image's CMD, untouched")
    end

    def test_reported_states_become_state_events_before_exit
      _out, err, status = Open3.capture3(env("FAKE_REPORT" => "working\\nnope\\nblocked\\n"), exe, "--session-id", "s-1",
                                         "--events", @events, @repo, "--", "true")
      assert status.success?, err
      kinds = events.map { |e| e["event"] }
      assert_equal "exit", kinds.last
      states = events.select { |e| e["event"] == "state" }
      refute_empty states
      assert(states.all? { |e| e["session_id"] == "s-1" && e["source"] == "agent" && e["schema"] == 1 })
      assert_equal "blocked", states.last["state"], "the latest state is delivered"
      assert_operator kinds.index("state"), :>, kinds.index("launch")
      refute File.exist?(state_dir("s-1")), "the dir is removed after the session"
      listing = File.read(File.join(@fake, "statedir"))
      assert_match(/^p.* report$/, listing)
      assert_match(/ shotgun-state$/, listing)
    end

    def test_a_flood_is_rate_limited
      flood = (["working\\nblocked\\n"] * 300).join + "idle\\n"
      _out, err, status = Open3.capture3(env("FAKE_REPORT" => flood), exe, "--events", @events, @repo, "--", "true")
      assert status.success?, err
      states = events.select { |e| e["event"] == "state" }.map { |e| e["state"] }
      assert_operator states.size, :<=, 6
      assert_equal "idle", states.last
    end

    def test_a_herdr_pane_turns_the_channel_on_and_never_reaches_the_sandbox
      socket = File.join(@tmp, "herdr.sock")
      _out, err, status = Open3.capture3(env("SHOTGUN_NO_LAUNCH" => "1", **herdr_env(socket)), exe, @repo)
      assert status.success?, err
      assert_includes err, ":/opt/shotgun/state:ro,z"
      refute_includes err, "HERDR"
      refute_includes err, socket
    end

    def test_reported_states_reach_herdr_for_the_launching_pane_then_it_is_released
      herdr = FakeHerdr.new(File.join(@tmp, "herdr.sock"))
      _out, err, status = Open3.capture3(env("FAKE_REPORT" => "working\\nidle\\n", **herdr_env(herdr.path)),
                                         exe, "--agent", "claude", @repo, "--", "true")
      assert status.success?, err
      requests = herdr.requests
      assert_equal "pane.release_agent", requests.last["method"]
      reports = requests.select { |r| r["method"] == "pane.report_agent" }
      refute_empty reports
      assert(requests.all? { |r| r.dig("params", "pane_id") == "w3:p7" && r.dig("params", "source") == "shotgun" })
      assert(reports.all? { |r| r.dig("params", "agent") == "claude" })
      assert_equal "idle", reports.last.dig("params", "state")
      run = File.readlines(File.join(@fake, "log")).find { |l| l.start_with?("run ") }
      refute_includes run, "HERDR"
      refute_includes run, herdr.path
    ensure
      herdr&.close
    end

    private

    def herdr_env(socket)
      {"HERDR_ENV" => "1", "HERDR_SOCKET_PATH" => socket, "HERDR_PANE_ID" => "w3:p7"}
    end

    def env(extra = {})
      {"HOME" => @home, "FAKE_DIR" => @fake, "PATH" => "#{@fake}:#{ENV.fetch("PATH")}"}.merge(extra)
    end

    def events
      File.exist?(@events) ? File.readlines(@events).map { |l| JSON.parse(l) } : []
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
