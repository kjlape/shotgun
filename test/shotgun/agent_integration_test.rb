require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"

# Claude Code and Codex in a real sandbox (pitches/archive/byo-cli-coding-agent.md):
# the default image runs both, each agent's vetted files appear read-only in
# its session-only home, writes to them fail, and nothing else from the
# host's agent directory shows up. Runs against a fake $HOME, so no real
# credential is ever read.
class Shotgun::AgentIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  PROBE = <<~SH
    home=$1; shift
    "$@" --version
    echo "creds<$(cat "$home/$CREDS")>"
    echo x > "$home/$CREDS" && echo WRITE-OK
    rm -f "$home/$CREDS" && echo RM-OK
    touch "$home/scratch" && echo HOME-WRITABLE
    echo "home<$(ls -A "$home" | tr '\\n' ' ')>"
    stat -c 'owner=%U mode=%a' "$home"
  SH

  def test_claude_code_runs_with_read_only_credentials_and_nothing_else
    with_home do |repo, home|
      dir = File.join(home, ".claude")
      FileUtils.mkdir_p(File.join(dir, "projects", "-home-me-secret-repo"))
      File.write(File.join(dir, ".credentials.json"), %({"fake":"claude-token"}))
      File.write(File.join(dir, "settings.json"), "{}")
      File.write(File.join(dir, "history.jsonl"), "do-not-leak\n")
      File.write(File.join(home, ".claude.json"), %({"projects":{"/home/me/secret-repo":{}}}))

      out = launch(home, repo, "claude", ".credentials.json", "/home/dev/.claude", "claude",
                   extra: 'cat /home/dev/.claude/.claude.json; echo')
      assert_match(/^2\.1\.\d+ \(Claude Code\)$/, out)
      assert_includes out, %(creds<{"fake":"claude-token"}>)
      refute_match(/WRITE-OK|RM-OK/, out)
      assert_includes out, "HOME-WRITABLE"
      assert_includes out, "owner=dev mode=700"
      listing = out[/^home<(.*)>$/, 1].split
      assert_equal %w[.claude.json .credentials.json scratch settings.json], listing.sort
      assert_includes out, %("hasCompletedOnboarding":true)
      refute_match(/do-not-leak|secret-repo/, out)
      assert_equal %({"fake":"claude-token"}), File.read(File.join(dir, ".credentials.json")), "host file unchanged"
    end
  end

  def test_codex_runs_with_read_only_credentials_and_a_session_copy_of_its_config
    with_home do |repo, home|
      dir = File.join(home, ".codex")
      FileUtils.mkdir_p(File.join(dir, "sessions", "2026"))
      File.write(File.join(dir, "auth.json"), %({"fake":"codex-token"}))
      File.write(File.join(dir, "config.toml"), %(model = "gpt-test"\n))
      File.write(File.join(dir, "history.jsonl"), "do-not-leak\n")
      File.write(File.join(dir, "state_5.sqlite"), "do-not-leak")

      out = launch(home, repo, "codex", "auth.json", "/home/dev/.codex", "codex",
                   extra: "cat /home/dev/.codex/config.toml; echo x > #{Shotgun::Agent::CODEX_FORWARDED_CONFIG} && echo FWD-WRITE-OK")
      assert_match(/^codex-cli 0\.\d+\.\d+$/, out)
      assert_includes out, %(creds<{"fake":"codex-token"}>)
      refute_match(/WRITE-OK|RM-OK/, out)
      assert_includes out, "HOME-WRITABLE"
      listing = out[/^home<(.*)>$/, 1].split
      # Codex's own scratch dirs (tmp/ from --version) may appear; nothing of the host's
      assert_equal %w[auth.json config.toml scratch], (listing - %w[tmp .tmp]).sort
      assert_includes out, %(model = "gpt-test")
      assert_includes out, %([projects."/workspace"]\ntrust_level = "trusted")
      refute_match(/do-not-leak/, out)
      assert_equal %(model = "gpt-test"\n), File.read(File.join(dir, "config.toml")), "host config unchanged"
    end
  end

  # pi's files stay home when another agent runs, and the other way round
  def test_only_the_chosen_agents_files_go_over
    with_home do |repo, home|
      FileUtils.mkdir_p(File.join(home, ".pi", "agent"))
      File.write(File.join(home, ".pi", "agent", "auth.json"), "pi-token")
      FileUtils.mkdir_p(File.join(home, ".codex"))
      File.write(File.join(home, ".codex", "auth.json"), "codex-token")
      script = "cat /home/dev/.pi/agent/auth.json /home/dev/.codex/auth.json 2>/dev/null; exit 0"
      out, err, status = Open3.capture3(env(home), exe, "--agent", "claude", repo, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, err
      refute_match(/pi-token|codex-token/, out)
      out, err, status = Open3.capture3(env(home), exe, repo, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, err
      assert_includes out, "pi-token"
      refute_includes out, "codex-token"
    end
  end

  private

  def launch(home, repo, agent, creds, agent_home, binary, extra:)
    script = "CREDS=#{creds}; #{PROBE}\n#{extra}\nexit 0"
    out, err, status = Open3.capture3(env(home), exe, "--agent", agent, repo, "--",
                                      "sh", "-c", script, "probe", agent_home, binary)
    assert_equal 0, status.exitstatus, out + err
    out
  end

  def with_home
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      repo = File.join(tmp, "repo")
      home = File.join(tmp, "home")
      FileUtils.mkdir_p([repo, home])
      yield sandbox_repo(repo), home
    end
  end

  # --yolo: the temp HOME has no approval store, and nothing here needs one
  def env(home)
    {"HOME" => home, **podman_engine_env}
  end
end
