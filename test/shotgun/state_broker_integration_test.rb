require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"
require "securerandom"
require_relative "../fake_herdr"

# The agent-state channel in a real sandbox: what the sandbox writes reaches
# the launcher's --events stream (and, in a herdr pane, a fake herdr socket),
# only as the three states, rate-limited; the sandbox sees nothing else of
# the host for it. No model is called and no real herdr pane is touched.
class Shotgun::StateBrokerIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def setup
    super
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    @repo = sandbox_repo(File.join(@tmp, "repo"))
    @events = File.join(@tmp, "events.jsonl")
    FileUtils.mkdir_p([@home, @repo])
    @id = "itest-#{SecureRandom.hex(3)}"
  end

  def teardown
    system("podman", "rm", "-f", "--filter", "label=shotgun.session=#{@id}", out: File::NULL, err: File::NULL) if @id # nil when setup skipped: an empty filter value matches every session
    super
    FileUtils.rm_rf(@tmp) if @tmp
  end

  def test_the_sandbox_reports_states_through_the_reporter
    out, status = launch(<<~SH)
      sh "$SHOTGUN_STATE" working
      sleep 0.5
      sh /opt/shotgun/state/shotgun-state blocked
      sleep 0.5
      sh /opt/shotgun/state/shotgun-state idle
      sleep 0.3
    SH
    assert status.success?, out
    assert_equal %w[working blocked idle], states
    refute File.exist?(File.join(@home, ".local/state/shotgun/agent-state", @id)), "the state dir outlived the session"
  end

  # the channel accepts state words only: no read path, nothing to replace
  def test_malformed_oversized_and_flooding_input_is_dropped
    out, status = launch(<<~'SH')
      f=/opt/shotgun/state/report
      printf 'done\n{"method":"pane.send_keys"}\nworking now\n' > "$f"
      head -c 100000 /dev/zero | tr '\0' 'x' > "$f"
      printf '\n' > "$f"
      i=0; while [ $i -lt 2000 ]; do echo working; echo blocked; i=$((i+1)); done > "$f"
      echo idle > "$f"
      sleep 0.5
      # nothing in the channel can be replaced or added to
      touch /opt/shotgun/state/x 2>/dev/null && echo WROTE-DIR
      rm -f "$f" 2>/dev/null; [ -p "$f" ] || echo REMOVED-FIFO
      echo "LS: $(ls -A /opt/shotgun/state | tr '\n' ' ')"
    SH
    assert status.success?, out
    refute_match(/WROTE-DIR|REMOVED-FIFO/, out)
    assert_match(/^LS: claude-settings.json codex-hooks.json codex-trust.toml pi-state.ts report shotgun-state $/, out)
    got = states
    assert_operator got.size, :<=, 8, "a flood is rate-limited: #{got.inspect}"
    assert_equal "idle", got.last
    assert((got - %w[working blocked idle]).empty?)
  end

  # Launched from a (fake) herdr pane: the state arrives tagged with the
  # launcher's pane, and the sandbox has no trace of herdr: no HERDR_*
  # variable, nothing at the socket's path, no unix socket file anywhere.
  def test_from_a_herdr_pane_states_reach_herdr_tagged_with_the_pane_and_the_socket_stays_out
    herdr = FakeHerdr.new(File.join(@tmp, "herdr.sock"))
    extra = {"HERDR_ENV" => "1", "HERDR_SOCKET_PATH" => herdr.path, "HERDR_PANE_ID" => "w9:p4"}
    out, status = launch(<<~SH, extra, events: false)
      env | grep -q '^HERDR' && echo HERDR-ENV
      [ -e #{herdr.path} ] && echo SOCKET-PATH
      [ -e #{@tmp} ] && echo TMP-VISIBLE
      echo "SOCKETS: $(find / -type s 2>/dev/null | grep -v -e '^/proc/' -e '^/sys/' | tr '\\n' ' ')"
      sh "$SHOTGUN_STATE" working
      sleep 0.4
      sh "$SHOTGUN_STATE" idle
      sleep 0.3
    SH
    assert status.success?, out
    refute_match(/HERDR-ENV|SOCKET-PATH|TMP-VISIBLE/, out)
    assert_match(/^SOCKETS: $/, out)
    assert herdr.wait_for { |r| r.any? { |q| q["method"] == "pane.release_agent" } }, herdr.requests.inspect
    requests = herdr.requests
    assert(requests.all? { |q| q.dig("params", "pane_id") == "w9:p4" })
    states = requests.select { |q| q["method"] == "pane.report_agent" }.map { |q| q.dig("params", "state") }
    assert_equal %w[working idle], states
    assert_equal "pi", requests.first.dig("params", "agent")
  ensure
    herdr&.close
  end

  # Claude Code's own hooks report through the channel. Offline: a fake
  # sign-in and a base URL nobody listens on (both forwarded from the test
  # HOME's ~/.claude; a key in settings.json's env would not be), so no model
  # is called; the session is stopped once the prompt has been reported.
  def test_claude_code_reports_its_session_and_prompt_through_its_hooks
    FileUtils.mkdir_p(File.join(@home, ".claude"))
    File.write(File.join(@home, ".claude", "settings.json"),
               JSON.generate({"env" => {"ANTHROPIC_BASE_URL" => "http://127.0.0.1:9"}}))
    File.write(File.join(@home, ".claude", ".credentials.json"),
               JSON.generate({"claudeAiOauth" => {"accessToken" => "fake", "refreshToken" => "fake", "expiresAt" => 4_102_444_800_000,
                                                  "scopes" => ["user:inference"], "subscriptionType" => "max"}}))
    got = run_until_working("claude", %w[claude -p hi])
    assert_equal "idle", got.first, "SessionStart reports idle: #{got.inspect}"
    assert_includes got, "working"
  end

  # Codex's hooks run only when trusted: the recorded trust (CODEX_TRUST)
  # must match what this image's Codex computes, or nothing is reported.
  # Offline: a provider with a dummy token at a dead local URL, forwarded
  # through the test HOME's ~/.codex/config.toml.
  def test_codex_reports_its_session_and_prompt_through_trusted_hooks
    FileUtils.mkdir_p(File.join(@home, ".codex"))
    File.write(File.join(@home, ".codex", "config.toml"), <<~TOML)
      model_provider = "fake"
      [model_providers.fake]
      name = "fake"
      base_url = "http://127.0.0.1:9/v1"
      experimental_bearer_token = "x"
      wire_api = "responses"
    TOML
    got = run_until_working("codex", %w[codex exec --skip-git-repo-check hi])
    assert_equal "idle", got.first, "SessionStart reports idle: #{got.inspect}"
    assert_includes got, "working"
  end

  # pi loads shotgun's extension (-e) and reports its new session as idle;
  # with no credentials it stops there, before any model call.
  def test_pi_reports_its_session_through_the_extension
    out, status = launch_agent("pi", %w[pi -p hi])
    refute status.success?, "pi has no credentials here"
    refute_match(/Failed to load extension/, out)
    assert_equal ["idle"], states
  end

  private

  def launch_agent(agent, args)
    Open3.capture2e(env, exe, "--headless", "--agent", agent, "--session-id", @id, "--events", @events,
                    @repo, "--", *args, stdin_data: "")
  end

  # Starts an agent with --events, waits for a "working" state, then stops
  # the session. @return [Array<String>] the states reported
  def run_until_working(agent, args)
    log = File.join(@tmp, "launcher.log")
    pid = Process.spawn(env, exe, "--headless", "--agent", agent, "--session-id", @id, "--events", @events,
                        @repo, "--", *args, in: File::NULL, out: log, err: log)
    deadline = Time.now + 90
    sleep 0.2 until states.include?("working") || events.any? { |e| e["event"] == "exit" } || Time.now > deadline
    system(env, exe, "stop", @id, out: File::NULL, err: File::NULL)
    Process.wait(pid)
    assert states.include?("working"), "no working state: #{states.inspect}\n#{File.read(log)}"
    states
  end

  def launch(script, extra = {}, events: true)
    args = ["--headless", "--session-id", @id, *(["--events", @events] if events)]
    out, status = Open3.capture2e(env.merge(extra), exe, *args, @repo, "--", "sh", "-c", script, stdin_data: "")
    [out, status]
  end

  def states
    events.select { |e| e["event"] == "state" }.map { |e| e["state"] }
  end

  def events
    File.exist?(@events) ? File.readlines(@events).map { |l| JSON.parse(l) } : []
  end

  def env
    {"HOME" => @home}.merge(podman_engine_env)
  end
end
