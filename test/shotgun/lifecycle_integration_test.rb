require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"
require "securerandom"

# A supervisor's view of real sessions: one shotgun process launches, others
# list and stop or kill the session by its id, and stopping cleans up what a
# normal exit does (the --rm container, the egress proxy and its network).
class Shotgun::LifecycleIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def setup
    super
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    @repo = sandbox_repo(File.join(@tmp, "repo"))
    @events = File.join(@tmp, "events.jsonl")
    @log = File.join(@tmp, "launcher.log")
    FileUtils.mkdir_p([@home, @repo])
    @id = "itest-#{SecureRandom.hex(3)}"
  end

  def teardown
    if @launcher
      Process.kill("KILL", @launcher) rescue nil
      Process.wait(@launcher) rescue nil
    end
    system("podman", "rm", "-f", "--filter", "label=shotgun.session=#{@id}", out: File::NULL, err: File::NULL) if @id # nil when setup skipped: an empty filter value matches every session
    super
    FileUtils.rm_rf(@tmp) if @tmp
  end

  def test_list_and_stop_a_live_session_started_by_another_process
    launch = start_session
    network = launch["egress"]["network"]
    assert_match(/\Ashotgun-egress-/, network)

    assert_equal "running", listed_state
    out, err, status = Open3.capture3(env, exe, "sessions")
    assert_equal 0, status.exitstatus, err
    assert_match(/^#{@id} +running /, out)

    out, err, status = Open3.capture3(env, exe, "stop", @id)
    assert_equal 0, status.exitstatus, out + err
    assert_equal "stopped session #{@id}\n", out
    _, launched = Process.wait2(@launcher)
    @launcher = nil
    ended = events.last
    assert_equal "exit", ended["event"]
    assert_equal "stopped", ended["reason"]
    assert_equal launched.exitstatus, ended["exit_code"]
    assert_equal "ended", listed_state
    refute podman_ok("network", "exists", network), "the egress network outlived the session"
    refute podman_ok("container", "exists", network), "the egress proxy outlived the session"
    refute podman_ok("container", "exists", launch["container"])
  end

  def test_kill_cleans_up_after_a_launcher_that_was_sigkilled
    launch = start_session
    network = launch["egress"]["network"]
    Process.kill("KILL", @launcher)
    Process.wait(@launcher)
    @launcher = nil
    assert_equal "running", listed_state, "the container outlives a SIGKILLed launcher"

    out, err, status = Open3.capture3(env, exe, "kill", @id)
    assert_equal 0, status.exitstatus, out + err
    assert_equal "killed session #{@id}\n", out
    assert_equal "ended", listed_state
    record = JSON.parse(Open3.capture3(env, exe, "sessions", @repo, "--json")[0]).first
    assert_equal "killed", record["exit"]["reason"]
    refute podman_ok("network", "exists", network), "kill removes the egress network a dead launcher left"
    refute podman_ok("container", "exists", network)
    refute podman_ok("container", "exists", launch["container"])
  end

  def test_a_launch_outside_allow_profiles_creates_no_container
    File.write(File.join(@repo, "compose.yml"), "services: {}\n")
    _out, err, status = Open3.capture3(env, exe, "--headless", "--allow-profiles", "repo", "--session-id", @id,
                                       "--events", @events, @repo, "--", "true")
    assert_equal 2, status.exitstatus, err
    assert_equal "profile_not_allowed", events.last["refusal"]
    out, = Open3.capture3("podman", "ps", "-a", "-q", "--filter", "label=shotgun.session=#{@id}")
    assert_empty out.strip, "no container was created"
    refute podman_ok("volume", "exists", Shotgun::Slug.state_volume(@repo)), "no state volume was created"
  end

  private

  def start_session
    @launcher = Process.spawn(env, exe, "--headless", "--egress", "--session-id", @id, "--events", @events,
                              @repo, "--", "sh", "-c", "sleep 300", in: File::NULL, out: @log, err: @log)
    assert wait_for(90) { events.any? { |e| e["event"] == "started" } || events.any? { |e| e["event"] == "exit" } },
           "the session never started: #{File.read(@log) rescue ""}"
    refute(events.any? { |e| e["event"] == "exit" }, "the session ended early: #{File.read(@log)}")
    assert wait_for(30) { listed_state == "running" }, "the container never showed up as running"
    events.find { |e| e["event"] == "launch" }
  end

  def listed_state
    out, _err, status = Open3.capture3(env, exe, "sessions", @repo, "--json")
    return nil unless status.success?

    JSON.parse(out).find { |s| s["id"] == @id }&.fetch("state")
  end

  def events
    File.exist?(@events) ? File.readlines(@events).map { |l| JSON.parse(l) } : []
  end

  def env
    {"HOME" => @home}.merge(podman_engine_env)
  end

  def podman_ok(*args)
    system("podman", *args, out: File::NULL, err: File::NULL)
  end

  def wait_for(seconds)
    (seconds * 10).times do
      return true if yield

      sleep 0.1
    end
    false
  end
end
