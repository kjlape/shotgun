require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"
require "securerandom"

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
    system("podman", "rm", "-f", "--filter", "label=shotgun.session=#{@id}", out: File::NULL, err: File::NULL)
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
    assert_match(/^LS: report shotgun-state $/, out)
    got = states
    assert_operator got.size, :<=, 8, "a flood is rate-limited: #{got.inspect}"
    assert_equal "idle", got.last
    assert((got - %w[working blocked idle]).empty?)
  end

  private

  def launch(script)
    out, status = Open3.capture2e(env, exe, "--headless", "--session-id", @id, "--events", @events,
                                  @repo, "--", "sh", "-c", script, stdin_data: "")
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
