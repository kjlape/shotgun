require_relative "../test_helper"
require "fileutils"
require "json"
require "tmpdir"
require_relative "../signing_helper"

class Shotgun::LifecycleTest < Minitest::Test
  L = Shotgun::Lifecycle

  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @repo = File.join(@tmp, "repo")
    FileUtils.mkdir_p(@repo)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def test_launch_fields_carry_the_signing_key_record_only_for_a_signing_plan
    skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
    home = File.join(@tmp, "home")
    FileUtils.mkdir_p(home)
    key = SigningHelper.with_signing_key(home)
    git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
    system(*git, "init", "-q", "-b", "main", @repo, exception: true)
    system(*git, "-C", @repo, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
    old = ENV["HOME"]
    ENV["HOME"] = home
    File.write(File.join(@repo, ".pi-sandbox"), "git = true\n")
    plain = L.launch_fields(Shotgun::Plan.for(@repo, []), container: "c")
    refute plain.key?("signing")
    File.write(File.join(@repo, ".pi-sandbox"), "git = true\nsigning = true\n")
    fields = L.launch_fields(Shotgun::Plan.for(@repo, []), container: "c")
    assert_equal key.to_record, fields["signing"]
    assert_equal %w[email expires fingerprint name public_key], fields["signing"].keys.sort
    refute_includes JSON.generate(fields), "PRIVATE KEY"
  ensure
    ENV["HOME"] = old
  end

  def test_exit_codes_are_the_documented_ones
    assert_equal 2, L::EXIT_REFUSED
    assert_equal 3, L::EXIT_LAUNCH_FAILED
    assert_equal 75, L::EXIT_APPROVAL_REQUIRED
  end

  def test_classify
    assert_equal ["agent_exited", 0], L.classify(0)
    assert_equal ["agent_exited", 2], L.classify(2), "an agent's 2 passes through; the reason tells it apart"
    assert_equal ["launch_failed", 3], L.classify(125)
    assert_equal ["stopped", 143], L.classify(143, stop: "stop")
    assert_equal ["stopped", 0], L.classify(0, stop: "stop"), "an agent that exits cleanly on SIGTERM"
    assert_equal ["killed", 137], L.classify(137, stop: "kill")
    assert_equal ["killed", 125], L.classify(125, stop: "kill")
    assert_equal ["interrupted", 143], L.classify(143, interrupted: true)
  end

  def test_mounts_lists_volumes_and_binds_but_not_secret_overlays
    argv = ["podman", "run", "--rm", "-v", "/r:/workspace:z", "--label", "shotgun.session=x",
            "-v", "state:/home/dev/.pi", "-v", "/h/.bundle:/home/dev/.bundle:ro,z",
            "-v", "/empty:/workspace/.env:ro", "--tmpfs", "/workspace/secrets:ro",
            "-w", "/workspace", "img", "sh", "-c", "-v", "/not:/a-mount"]
    assert_equal [
      {"type" => "bind", "source" => "/r", "target" => "/workspace", "mode" => "rw"},
      {"type" => "volume", "source" => "state", "target" => "/home/dev/.pi", "mode" => "rw"},
      {"type" => "bind", "source" => "/h/.bundle", "target" => "/home/dev/.bundle", "mode" => "ro"}
    ], L.mounts(argv, image: "img", source: "/empty")
    assert_equal ["/r", "state"], L.mounts(argv, image: "img", source: [nil, "/empty", "/h/.bundle"]).map { |m| m["source"] }
  end

  def test_exit_record_is_written_once
    dir = File.join(@tmp, "s")
    FileUtils.mkdir_p(dir)
    assert L.write_exit(dir, "a", L.exit_record(code: 0, reason: "agent_exited", agent_status: 0))
    refute L.write_exit(dir, "a", L.exit_record(code: nil, reason: "stopped"))
    exit = L.read_exit(dir, "a")
    assert_equal "agent_exited", exit["reason"]
    assert_equal 0, exit["agent_exit_status"]
    assert_nil L.read_exit(dir, "b")
    assert_empty Dir.glob(File.join(dir, "*.tmp"))
  end

  def test_stop_requests
    dir = File.join(@tmp, "s")
    FileUtils.mkdir_p(dir)
    assert_nil L.stop_request(dir, "a")
    L.request_stop(dir, "a", "stop")
    assert_equal "stop", L.stop_request(dir, "a")
    L.request_stop(dir, "a", "kill")
    assert_equal "kill", L.stop_request(dir, "a")
  end

  def test_state
    live = ->(_) { true }
    dead = ->(_) { false }
    ws = {"id" => "a", "git" => false, "pid" => 1}
    git = {"id" => "b", "pid" => 1, "delivered" => true}
    ended = {"reason" => "agent_exited"}
    assert_equal "running", L.state(ws, exit: nil, running: ["a"], alive: dead)
    assert_equal "running", L.state(git, exit: nil, running: ["b"], alive: dead)
    assert_equal "delivered", L.state(git, exit: ended, running: [], alive: dead)
    assert_equal "delivered", L.state(git.merge("pid" => nil), exit: nil, running: [], alive: dead), "an old record"
    assert_equal "ended", L.state(ws, exit: ended, running: [], alive: live)
    assert_equal "starting", L.state(ws, exit: nil, running: [], alive: live)
    assert_equal "ended", L.state(ws, exit: nil, running: [], alive: dead), "the launcher was SIGKILLed"
    assert_equal "unknown", L.state(ws, exit: nil, running: nil, alive: live)
    assert_equal "ended", L.state(ws, exit: ended, running: nil, alive: live)
  end

  def test_events_are_json_lines
    path = File.join(@tmp, "events.jsonl")
    events = L::Events.open(path, repo: @repo)
    assert events.enabled?
    events.emit("launch", "session_id" => "a", "profile" => "repo")
    events.emit("exit", "session_id" => "a", "exit_code" => 0)
    lines = File.readlines(path).map { |l| JSON.parse(l) }
    assert_equal %w[launch exit], lines.map { |l| l["event"] }
    assert(lines.all? { |l| l["schema"] == 1 && l["session_id"] == "a" && l["time"] })
    assert_equal 0o600, File.stat(path).mode & 0o777
  end

  def test_events_refuse_a_file_inside_the_repo
    [File.join(@repo, "events"), File.join(@repo, "sub", "..", "events"), @repo].each do |path|
      err = assert_raises(Shotgun::Error) { L::Events.open(path, repo: @repo) }
      assert_match(/inside the repo/, err.message)
    end
    link = File.join(@tmp, "link")
    File.symlink(@repo, link)
    assert_raises(Shotgun::Error) { L::Events.open(File.join(link, "events"), repo: @repo) }
    refute File.exist?(File.join(@repo, "events"))
  end

  def test_no_events_path_is_a_no_op
    events = L::Events.open(nil, repo: @repo)
    refute events.enabled?
    events.emit("exit", "session_id" => "a")
  end

  def test_containers_and_signal
    calls = []
    podman = lambda do |args|
      calls << args
      args.first == "ps" ? ["c1\nc2\n", true] : ["", true]
    end
    assert_equal %w[c1 c2], L.containers("run-1", podman: podman)
    assert_equal ["ps", "-q", "--filter", "label=shotgun.session=run-1"], calls.last
    L.signal("run-1", %w[c1], "stop", podman: podman)
    assert_equal ["stop", "--time", Shotgun::Runner::STOP_TIMEOUT.to_s, "c1"], calls.last
    L.signal("run-1", %w[c1], "kill", podman: podman)
    assert_equal ["kill", "--signal", "KILL", "c1"], calls.last
    assert_raises(Shotgun::Error) { L.containers("x", podman: ->(_) { ["boom", false] }) }
  end
end
