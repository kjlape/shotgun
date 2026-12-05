require_relative "../test_helper"
require "tmpdir"
require "fileutils"
require_relative "../fake_herdr"

module Shotgun
  class StateBrokerTest < Minitest::Test
    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      FileUtils.mkdir_p(@home)
      @old_home = ENV["HOME"]
      ENV["HOME"] = @home
    end

    def teardown
      ENV["HOME"] = @old_home
      FileUtils.rm_rf(@tmp)
    end

    # --- Lines: what the FIFO accepts

    def test_lines_accept_exactly_the_three_states
      lines = StateBroker::Lines.new
      assert_equal %w[working blocked idle], lines.feed("working\nblocked\nidle\n")
      assert_equal 0, lines.dropped
    end

    def test_lines_drop_anything_else
      lines = StateBroker::Lines.new
      got = lines.feed("done\nWorking\n working\nworking \n\nidle\x00\n{\"state\":\"idle\"}\npane=1 idle\n")
      assert_empty got
      assert_equal 8, lines.dropped
    end

    def test_a_partial_line_waits_for_its_newline
      lines = StateBroker::Lines.new
      assert_empty lines.feed("work")
      assert_equal ["working"], lines.feed("ing\nid")
      assert_equal ["idle"], lines.feed("le\n")
    end

    def test_an_oversized_line_is_dropped_whole_even_if_it_ends_in_a_state
      lines = StateBroker::Lines.new
      got = lines.feed("#{"x" * 100}working\nidle\n")
      assert_equal ["idle"], got
      assert_equal 1, lines.dropped
      # split across feeds too
      lines = StateBroker::Lines.new
      assert_empty lines.feed("a" * (StateBroker::MAX_LINE + 1))
      assert_empty lines.feed("working")
      assert_equal ["blocked"], lines.feed("\nblocked\n")
    end

    def test_lines_take_binary_garbage
      lines = StateBroker::Lines.new
      assert_equal ["idle"], lines.feed("\xff\xfe\n".b + "idle\n")
    end

    # --- Limiter: coalescing rate limit

    def test_limiter_sends_the_first_state_at_once_and_coalesces_a_burst_to_the_latest
      limiter = StateBroker::Limiter.new(interval: 1.0)
      limiter.offer("working")
      assert_equal "working", limiter.take(10.0)
      limiter.offer("blocked")
      limiter.offer("idle")
      assert_nil limiter.take(10.5)
      assert_in_delta 0.5, limiter.wait(10.5)
      assert_equal "idle", limiter.take(11.0)
      assert_nil limiter.take(20.0)
    end

    def test_limiter_skips_a_repeat_of_the_last_state
      limiter = StateBroker::Limiter.new(interval: 0.0)
      limiter.offer("working")
      assert_equal "working", limiter.take(1.0)
      limiter.offer("working")
      assert_nil limiter.take(2.0)
      assert_nil limiter.wait(2.0)
    end

    def test_limiter_force_flushes_the_pending_state
      limiter = StateBroker::Limiter.new(interval: 100.0)
      limiter.offer("working")
      limiter.take(1.0)
      limiter.offer("idle")
      assert_nil limiter.take(1.1)
      assert_equal "idle", limiter.take(1.1, force: true)
    end

    # --- argv

    def test_args_mount_the_dir_read_only_and_name_the_reporter
      assert_equal [], StateBroker.args(nil)
      assert_equal ["-v", "/h/d:/opt/shotgun/state:ro,z", "-e", "SHOTGUN_STATE=/opt/shotgun/state/shotgun-state"],
                   StateBroker.args("/h/d")
    end

    # --- the reporter script

    def test_helper_script_ignores_unknown_states_and_never_fails
      dir = File.join(@tmp, "d")
      FileUtils.mkdir_p(dir)
      script = File.join(dir, "s")
      File.write(script, StateBroker::HELPER_SCRIPT)
      # no FIFO at the sandbox path on this host: exits 0 quietly
      assert system("sh", script, "working", out: File::NULL, err: File::NULL)
      assert system("sh", script, "bogus", out: File::NULL, err: File::NULL)
      assert system("sh", script, out: File::NULL, err: File::NULL)
    end

    # --- the broker over a real FIFO

    def test_broker_delivers_states_written_into_the_fifo_and_removes_its_dir
      got = Queue.new
      broker = StateBroker.open(Paths.state_dir("s-1"), [->(s) { got << s }])
      fifo = File.join(broker.dir, StateBroker::FIFO)
      assert File.pipe?(fifo)
      assert_equal 0o600, File.stat(fifo).mode & 0o777
      assert File.executable?(File.join(broker.dir, StateBroker::HELPER))
      File.open(fifo, "w") { |f| f.write("working\n") }
      assert_equal "working", pop(got)
      File.open(fifo, "w") { |f| f.write("garbage\n#{"y" * 64}\nidle\n") }
      assert_equal "idle", pop(got)
      broker.close
      assert_equal 2, broker.dropped
      refute File.exist?(broker.dir)
      broker.close # twice is fine
    end

    def test_a_flood_is_coalesced_and_the_last_state_still_arrives
      got = []
      lock = Mutex.new
      broker = StateBroker.open(Paths.state_dir("s-2"), [->(s) { lock.synchronize { got << s } }])
      fifo = File.join(broker.dir, StateBroker::FIFO)
      File.open(fifo, "w") do |f|
        2000.times { |i| f.write(i.even? ? "working\n" : "blocked\n") }
        f.write("idle\n")
      end
      sleep 0.3
      broker.close
      assert_operator got.size, :<=, 6, "a flood is rate-limited, got #{got.size}"
      assert_equal "idle", got.last
    end

    def test_a_failing_sink_does_not_silence_the_others
      got = Queue.new
      broker = StateBroker.open(Paths.state_dir("s-3"), [->(_) { raise "herdr gone" }, ->(s) { got << s }])
      File.open(File.join(broker.dir, StateBroker::FIFO), "w") { |f| f.write("blocked\n") }
      assert_equal "blocked", pop(got)
    ensure
      broker&.close
    end

    # --- the agents' hook files

    def test_claude_settings_map_its_hooks_to_states
      hooks = StateBroker.claude_settings["hooks"]
      state = ->(event) { hooks.fetch(event).first["hooks"].first["command"].split.last }
      assert_equal "idle", state.call("SessionStart")
      assert_equal "working", state.call("UserPromptSubmit")
      assert_equal "working", state.call("PreToolUse")
      assert_equal "working", state.call("PostToolUse")
      assert_equal "blocked", state.call("PermissionRequest")
      assert_equal "blocked", state.call("Notification")
      assert_equal "permission_prompt|elicitation_dialog", hooks["Notification"].first["matcher"]
      assert_equal "idle", state.call("Stop")
      assert_equal "idle", state.call("StopFailure")
      assert(hooks.values.flatten.flat_map { |h| h["hooks"] }.all? { |h| h["command"].start_with?("sh /opt/shotgun/state/shotgun-state ") })
    end

    def test_the_broker_writes_the_agents_hook_files_read_only
      broker = StateBroker.open(Paths.state_dir("s-5"), [])
      path = File.join(broker.dir, "claude-settings.json")
      assert_equal StateBroker.claude_settings, JSON.parse(File.read(path))
      assert_equal 0o444, File.stat(path).mode & 0o777
    ensure
      broker&.close
    end

    def test_pi_extension_writes_only_states_to_the_fifo_without_blocking
      ext = StateBroker.agent_files.fetch("pi-state.ts")
      assert_includes ext, %(const FIFO = "/opt/shotgun/state/report";)
      assert_includes ext, "O_NONBLOCK"
      assert_includes ext, %(fs.writeSync(fd, state + "\\n");)
      %w[session_start agent_start agent_settled herdr:blocked].each { |event| assert_includes ext, %("#{event}") }
    end

    # --- herdr (a fake socket; never the real one)

    def test_herdr_is_detected_only_with_all_three_variables
      full = {"HERDR_ENV" => "1", "HERDR_SOCKET_PATH" => "/s", "HERDR_PANE_ID" => "w1:p2"}
      assert_equal StateBroker::Herdr::Target.new("/s", "w1:p2"), StateBroker::Herdr.detect(full)
      assert_nil StateBroker::Herdr.detect(full.merge("HERDR_ENV" => "0"))
      assert_nil StateBroker::Herdr.detect(full.except("HERDR_SOCKET_PATH"))
      assert_nil StateBroker::Herdr.detect(full.merge("HERDR_PANE_ID" => ""))
      assert_nil StateBroker::Herdr.detect({})
    end

    def test_herdr_requests_name_only_the_launching_pane
      target = StateBroker::Herdr::Target.new("/s", "w1:p2")
      report = StateBroker::Herdr.report_request(target, "blocked", agent: "claude", seq: 7)
      assert_equal "pane.report_agent", report["method"]
      assert_equal({"pane_id" => "w1:p2", "source" => "shotgun", "agent" => "claude", "state" => "blocked", "seq" => 7},
                   report["params"])
      release = StateBroker::Herdr.release_request(target, agent: "claude", seq: 8)
      assert_equal "pane.release_agent", release["method"]
      assert_equal({"pane_id" => "w1:p2", "source" => "shotgun", "agent" => "claude", "seq" => 8}, release["params"])
    end

    def test_reporter_sends_states_then_releases_the_pane
      herdr = FakeHerdr.new(File.join(@tmp, "h.sock"))
      reporter = StateBroker::Herdr::Reporter.new(StateBroker::Herdr::Target.new(herdr.path, "w1:p2"), agent: "pi")
      broker = StateBroker.open(Paths.state_dir("s-4"), [reporter])
      File.open(File.join(broker.dir, StateBroker::FIFO), "w") { |f| f.write("working\n") }
      assert herdr.wait_for { |r| r.size == 1 }
      broker.close
      methods = herdr.requests.map { |r| r["method"] }
      assert_equal %w[pane.report_agent pane.release_agent], methods
      assert_equal "working", herdr.requests.first.dig("params", "state")
      seqs = herdr.requests.map { |r| r.dig("params", "seq") }
      assert_operator seqs[1], :>, seqs[0]
    ensure
      herdr&.close
    end

    def test_a_missing_herdr_socket_fails_quietly
      target = StateBroker::Herdr::Target.new(File.join(@tmp, "nope.sock"), "w1:p2")
      assert_nil StateBroker::Herdr.call(target, StateBroker::Herdr.release_request(target, agent: "pi", seq: 1))
    end

    def test_a_herdr_that_never_answers_times_out
      path = File.join(@tmp, "mute.sock")
      server = UNIXServer.new(path)
      target = StateBroker::Herdr::Target.new(path, "w1:p2")
      started = Time.now
      assert_nil StateBroker::Herdr.call(target, StateBroker::Herdr.release_request(target, agent: "pi", seq: 1),
                                         timeout: 0.2)
      assert_operator Time.now - started, :<, 2
    ensure
      server&.close
    end

    private

    def pop(queue, timeout: 3)
      deadline = Time.now + timeout
      until Time.now > deadline
        return queue.pop(true) unless queue.empty?

        sleep 0.02
      end
      flunk "no state delivered"
    end
  end
end
