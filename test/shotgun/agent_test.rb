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

  def test_codex_gets_a_session_only_home
    args = Shotgun::Agent.args(Shotgun::Agent.fetch("codex"))
    assert_equal ["--tmpfs", "/home/dev/.codex:rw,exec,nosuid,nodev,mode=0700,U",
                  "-e", "CODEX_HOME=/home/dev/.codex"], args
  end

  # the setup copies the forwarded config into the home and trusts
  # /workspace, once; run here against temp paths standing in for the
  # sandbox's
  def test_codex_setup_copies_the_config_and_trusts_the_workspace
    Dir.mktmpdir do |tmp|
      forwarded = File.join(tmp, "forward.toml")
      home = File.join(tmp, "home")
      FileUtils.mkdir_p(home)
      File.write(forwarded, %(model = "gpt-x"\n[features]\nweb = true\n))
      out = codex_setup(forwarded, home)
      assert_equal %(model = "gpt-x"\n[features]\nweb = true\n\n[projects."/workspace"]\ntrust_level = "trusted"\n), out
      assert_equal "gpt-x", TomlRB.parse(out)["model"]
      assert_equal "trusted", TomlRB.parse(out).dig("projects", "/workspace", "trust_level")

      File.write(forwarded, %([projects."/workspace"]\ntrust_level = "untrusted"\n))
      assert_equal File.read(forwarded), codex_setup(forwarded, home), "the host's own say about /workspace wins"

      File.delete(forwarded)
      File.delete(File.join(home, "config.toml"))
      assert_equal %(\n[projects."/workspace"]\ntrust_level = "trusted"\n), codex_setup(forwarded, home), "no host config"
    end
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

  # --- the agent-state channel's hook wiring (StateBroker)

  def test_claude_gets_its_state_settings_only_with_the_channel_on
    spec = Shotgun::Agent.fetch("claude")
    on = Shotgun::Agent.command(spec, [], state: true)
    assert_equal ["claude", "--settings", "/opt/shotgun/state/claude-settings.json"], on.drop(4)
    assert_equal ["claude"], Shotgun::Agent.command(spec, []).drop(4)
    assert_equal ["claude", "--settings", "/opt/shotgun/state/claude-settings.json", "-p", "hi"],
                 Shotgun::Agent.command(spec, %w[claude -p hi], state: true).drop(4)
    assert_equal ["/usr/local/bin/claude", "--settings", "/opt/shotgun/state/claude-settings.json"],
                 Shotgun::Agent.command(spec, %w[/usr/local/bin/claude], state: true).drop(4)
    # another command is left alone
    assert_equal %w[sh -c true], Shotgun::Agent.command(spec, %w[sh -c true], state: true).drop(4)
  end

  # pi launches exactly as before unless the channel is on
  def test_pi_loads_the_state_extension_only_with_the_channel_on
    pi = Shotgun::Agent.fetch("pi")
    ext = ["-e", "/opt/shotgun/state/pi-state.ts"]
    assert_equal [], Shotgun::Agent.command(pi, [])
    assert_equal %w[pi -p hi], Shotgun::Agent.command(pi, %w[pi -p hi])
    assert_equal ["pi", *ext], Shotgun::Agent.command(pi, [], state: true)
    assert_equal ["pi", *ext, "-p", "hi"], Shotgun::Agent.command(pi, %w[pi -p hi], state: true)
    # a custom image's CMD is unknown, and other commands are left alone
    assert_equal [], Shotgun::Agent.command(pi, [], state: true, default_image: false)
    assert_equal %w[sh -c true], Shotgun::Agent.command(pi, %w[sh -c true], state: true)
  end

  # Codex runs hooks only once trusted: the setup installs the hooks and the
  # trust records together, and only with the channel's dir present
  def test_codex_setup_installs_state_hooks_and_their_trust_only_with_the_channel
    Dir.mktmpdir do |tmp|
      home = File.join(tmp, "home")
      state = File.join(tmp, "state")
      FileUtils.mkdir_p([home, state])
      forwarded = File.join(tmp, "forward.toml")
      File.write(forwarded, %(model = "gpt-x"\n[features]\nhooks = true\n))
      codex_setup(forwarded, home)
      refute File.exist?(File.join(home, "hooks.json")), "no channel, no hooks"

      Shotgun::StateBroker.agent_files.each { |name, text| File.write(File.join(state, name), text) }
      FileUtils.rm_f(File.join(home, "config.toml"))
      config = TomlRB.parse(codex_setup(forwarded, home, state: state))
      assert_equal Shotgun::StateBroker.codex_hooks, JSON.parse(File.read(File.join(home, "hooks.json")))
      assert_equal "gpt-x", config["model"]
      assert_equal true, config.dig("features", "hooks")
      trusted = config.dig("hooks", "state")
      assert_equal Shotgun::StateBroker::CODEX_TRUST.keys.map { |e| "/home/dev/.codex/hooks.json:#{e}:0:0" }.sort, trusted.keys.sort
      assert_equal Shotgun::StateBroker::CODEX_TRUST["stop"], trusted["/home/dev/.codex/hooks.json:stop:0:0"]["trusted_hash"]
    end
  end

  # every hook in codex_hooks has a trust record, and nothing else does
  def test_codex_trust_covers_exactly_the_hooks
    events = Shotgun::StateBroker.codex_hooks["hooks"].keys.map { |e| e.gsub(/([a-z])([A-Z])/, '\\1_\\2').downcase }
    assert_equal events.sort, Shotgun::StateBroker::CODEX_TRUST.keys.sort
  end

  private

  # runs the wrapper with only `bin` on PATH (a host that has the real
  # agent installed must not satisfy the check)
  def run_wrapper(agent, bin, command)
    argv = Shotgun::Agent.command(Shotgun::Agent.fetch(agent), command)
    Open3.capture3({"PATH" => bin}, "/bin/sh", *argv[1..])
  end

  def codex_setup(forwarded, home, state: "/nonexistent/state")
    script = Shotgun::Agent.fetch("codex").setup
                           .gsub(Shotgun::Agent::CODEX_FORWARDED_CONFIG, forwarded)
                           .gsub("/home/dev/.codex", home)
                           .gsub(Shotgun::Agent::STATE_DIR, state)
    _, err, status = Open3.capture3("/bin/sh", "-c", script)
    assert status.success?, err
    File.read(File.join(home, "config.toml"))
  end

end
