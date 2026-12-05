require_relative "../test_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

class Shotgun::AgentTest < Minitest::Test
  def test_fetch_knows_the_built_in_agents
    assert_equal %w[pi claude codex], Shotgun::Agent::BUILTIN.keys
    assert_equal "claude", Shotgun::Agent.fetch("claude").name
  end

  def test_fetch_refuses_an_unknown_or_missing_name
    error = assert_raises(Shotgun::Error) { Shotgun::Agent.fetch("aider") }
    assert_equal 'agent: unknown agent "aider" (expected one of: pi, claude, codex)', error.message
    error = assert_raises(Shotgun::Error) { Shotgun::Agent.fetch("") }
    assert_match(/--agent needs a name/, error.message)
  end

  # pi launches exactly as before: no wrapper, no flags, the image's CMD
  def test_pi_command_and_args_are_untouched
    pi = Shotgun::Agent.fetch("pi")
    assert_equal [], Shotgun::Agent.command(pi, [])
    assert_equal %w[echo hi], Shotgun::Agent.command(pi, %w[echo hi])
    assert_empty Shotgun::Agent.args(pi)
    assert_empty Shotgun::Agent.args(nil)
  end

  def test_other_agents_run_their_default_or_the_args_behind_the_wrapper
    claude = Shotgun::Agent.fetch("claude")
    sh, flag, script, name, *rest = Shotgun::Agent.command(claude, [])
    assert_equal ["sh", "-c", "shotgun-agent"], [sh, flag, name]
    assert_equal ["claude"], rest
    assert_match(/command -v claude/, script)
    assert_match(/exec "\$@"/, script)
    assert_equal %w[shotgun-agent claude -p hi], Shotgun::Agent.command(claude, %w[claude -p hi]).last(4)
    assert_equal %w[shotgun-agent codex], Shotgun::Agent.command(Shotgun::Agent.fetch("codex"), []).last(2)
  end

  def test_the_wrapper_execs_the_command_when_the_binary_is_present
    Dir.mktmpdir do |bin|
      tool = File.join(bin, "claude")
      File.write(tool, "#!/bin/sh\necho claude-ran \"$@\"\n")
      File.chmod(0o755, tool)
      out, err, status = run_wrapper("claude", bin, %w[claude --version])
      assert status.success?, err
      assert_equal "claude-ran --version\n", out
    end
  end

  def test_the_wrapper_names_a_missing_binary_and_exits_127
    Dir.mktmpdir do |bin|
      out, err, status = run_wrapper("codex", bin, %w[codex])
      assert_equal 127, status.exitstatus
      assert_empty out
      assert_match(/shotgun: the codex agent needs codex on PATH and this image has none/, err)
    end
  end

  private

  # runs the wrapper with only `bin` on PATH (a host that has the real
  # agent installed must not satisfy the check)
  def run_wrapper(agent, bin, command)
    argv = Shotgun::Agent.command(Shotgun::Agent.fetch(agent), command)
    Open3.capture3({"PATH" => bin}, "/bin/sh", *argv[1..])
  end

  # the session-only home: a tmpfs owned by the image's user, plus env; the
  # setup seeds a minimal account file (onboarding done, /workspace trusted)
  def test_claude_gets_a_session_only_home_env_and_a_seed
    claude = Shotgun::Agent.fetch("claude")
    args = Shotgun::Agent.args(claude)
    assert_equal ["--tmpfs", "/home/dev/.claude:rw,exec,nosuid,nodev,mode=0700,U"], args.first(2)
    env = args.each_slice(2).select { |flag, _| flag == "-e" }.map(&:last)
    assert_includes env, "CLAUDE_CONFIG_DIR=/home/dev/.claude"
    assert_includes env, "DISABLE_AUTOUPDATER=1"
    assert_includes env, "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
    assert_includes env, "ENABLE_CLAUDEAI_MCP_SERVERS=false"
    refute(env.any? { |e| e.match?(/TOKEN|KEY|SECRET/) }, "no credential in the environment")

    seed = claude.setup[/'(\{.*\})'/, 1]
    assert_equal({"hasCompletedOnboarding" => true,
                  "projects" => {"/workspace" => {"hasTrustDialogAccepted" => true,
                                                  "hasCompletedProjectOnboarding" => true}}}, JSON.parse(seed))
    assert_match(%r{\[ -e /home/dev/.claude/.claude.json \] \|\|}, claude.setup, "never overwrites an existing one")
    refute_match(/dangerously|bypassPermissions|permission-mode/, claude.setup + claude.command.join(" "))
  end
end
