require "shellwords"
require_relative "error"

# The coding agents shotgun knows how to run (pitches/archive/byo-cli-coding-agent.md).
# Each is a small description, not a plugin: what it runs, which binary must
# be on the image's PATH, the writable home it needs inside the sandbox, its
# environment, the hosts it needs under the egress allowlist, and a setup
# snippet run inside the sandbox before it starts. Which host files each may
# forward read-only is the vetted list in Harness (VETTED, keyed by the same
# name) — the one place forwarded config is audited.
#
# pi is the default and launches exactly as before this table existed: no
# wrapper, no extra flags, the image's own CMD when no command is given.
class Shotgun::Agent
  # name:    what --agent and .pi-sandbox `agent` take
  # command: the default command when the launch names none (nil: the image's CMD)
  # binary:  checked on the sandbox's PATH before anything runs (nil: no check)
  # home:    a writable directory the agent keeps its state in, created empty
  #          for each session (a tmpfs) and gone when it ends; nil for none
  # env:     {VAR => value} set in the sandbox (never credentials)
  # hosts:   hosts the egress allowlist lets through when this agent is chosen
  # setup:   shell run inside the sandbox before the command; nil for none
  # state_flags: flags inserted after the agent's binary when the agent-state
  #          channel is on (StateBroker), wiring its state hooks to files in
  #          the session's state dir; nil when it needs none
  Spec = Struct.new(:name, :command, :binary, :home, :env, :hosts, :setup, :state_flags, keyword_init: true)

  DEFAULT = "pi"

  # where Harness binds the host's ~/.codex/config.toml (read-only); the
  # setup copies it into the session-only home
  CODEX_FORWARDED_CONFIG = "/opt/shotgun/forward/codex/config.toml"
  # the session's state dir in the sandbox (StateBroker::SANDBOX_DIR)
  STATE_DIR = "/opt/shotgun/state"

  BUILTIN = {
    # With the agent-state channel on, pi loads shotgun's state extension
    # (StateBroker::PI_EXTENSION) from the state dir.
    "pi" => Spec.new(name: "pi", command: nil, binary: nil, home: nil, env: {}, hosts: [], setup: nil,
                     state_flags: ["-e", "#{STATE_DIR}/pi-state.ts"]),
    # Claude Code. Its config dir is the session-only home (CLAUDE_CONFIG_DIR
    # also moves .claude.json in there). Updater, telemetry and claude.ai
    # connectors (the account's mail, drives, …) are off. The setup seeds a
    # minimal .claude.json so it starts without onboarding and without the
    # trust dialog for /workspace (the sandbox is the boundary; its
    # permission prompts are untouched), and uses the image's rg when there
    # is one (the bundled one needs glibc).
    "claude" => Spec.new(
      name: "claude", command: ["claude"], binary: "claude", home: "/home/dev/.claude",
      env: {"CLAUDE_CONFIG_DIR" => "/home/dev/.claude", "DISABLE_AUTOUPDATER" => "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" => "1", "ENABLE_CLAUDEAI_MCP_SERVERS" => "false"},
      # the API, and where OAuth tokens are refreshed
      # (code.claude.com/docs/en/network-config)
      hosts: %w[api.anthropic.com platform.claude.com],
      # its state hooks (StateBroker.claude_settings) as an extra settings
      # layer: the host's settings.json may be bound read-only in the home
      state_flags: ["--settings", "#{STATE_DIR}/claude-settings.json"],
      setup: <<~SH
        [ -e /home/dev/.claude/.claude.json ] || printf '%s\\n' '{"hasCompletedOnboarding":true,"projects":{"/workspace":{"hasTrustDialogAccepted":true,"hasCompletedProjectOnboarding":true}}}' > /home/dev/.claude/.claude.json
        if command -v rg >/dev/null 2>&1; then export USE_BUILTIN_RIPGREP=0; fi
      SH
    ),
    # Codex. CODEX_HOME is the session-only home. Its config.toml is
    # forwarded read-only to a side path (Harness) and copied into the home
    # by the setup, with /workspace marked trusted unless the host's config
    # already says something about it: Codex writes its trust decision into
    # config.toml, which a read-only bind would make fail, and the copy only
    # lives as long as the session. Its credentials (auth.json) are bound
    # read-only in place, never copied. With the agent-state channel on, the
    # setup also installs Codex's state hooks and their trust records from
    # the state dir (StateBroker.codex_hooks, CODEX_TRUST); the host's
    # hooks.json is never forwarded.
    "codex" => Spec.new(
      name: "codex", command: ["codex"], binary: "codex", home: "/home/dev/.codex",
      env: {"CODEX_HOME" => "/home/dev/.codex"},
      # the API (API-key sign-in), ChatGPT's backend that a ChatGPT sign-in
      # talks to (streaming over a websocket through the same CONNECT), and
      # where its tokens are refreshed
      hosts: %w[api.openai.com chatgpt.com auth.openai.com],
      setup: <<~SH
        if [ -f #{CODEX_FORWARDED_CONFIG} ]; then cat #{CODEX_FORWARDED_CONFIG} > /home/dev/.codex/config.toml; fi
        if ! grep -qF '[projects."/workspace"]' /home/dev/.codex/config.toml 2>/dev/null; then
          printf '\\n[projects."/workspace"]\\ntrust_level = "trusted"\\n' >> /home/dev/.codex/config.toml
        fi
        if [ -f #{STATE_DIR}/codex-hooks.json ]; then
          cat #{STATE_DIR}/codex-hooks.json > /home/dev/.codex/hooks.json
          cat #{STATE_DIR}/codex-trust.toml >> /home/dev/.codex/config.toml
        fi
      SH
    )
  }.freeze

  # @param name [String]  @return [Spec]
  # @raise [Shotgun::Error] for a name that is not built in
  def self.fetch(name)
    BUILTIN.fetch(name) do
      raise Shotgun::Error, "agent: #{name.to_s.empty? ? "--agent needs a name" : "unknown agent #{name.inspect}"} " \
                            "(expected one of: #{BUILTIN.keys.join(", ")})"
    end
  end

  # The command the sandbox runs. pi's is the launch's own args, untouched
  # (empty: the image's CMD). Every other agent's — its default command when
  # args are empty, args verbatim otherwise — runs behind a small sh wrapper
  # that first checks the agent's binary is on PATH (so a custom image
  # without it fails at once, naming what is missing, instead of with a bare
  # "not found" from deep inside a supervisor's run), then runs the agent's
  # setup, then execs the command.
  # With the agent-state channel on (state), the agent's state_flags go
  # right after its binary when the command starts with it (`claude …`);
  # any other command is left alone and reports nothing by itself. pi's
  # empty args stand for the image's CMD, which is `pi` only in the default
  # image (default_image), so only there do they become `pi -e …`; with the
  # channel off pi's args stay untouched.
  # @param spec [Spec]  @param args [Array<String>]  @param state [Boolean]
  # @param default_image [Boolean] the launch runs the default image
  # @return [Array<String>]
  def self.command(spec, args, state: false, default_image: true)
    if spec.binary.nil?
      return args unless state && spec.state_flags

      return default_image ? [spec.name, *spec.state_flags] : args if args.empty?

      return with_state_flags(spec, args)
    end

    command = args.empty? ? spec.command : args
    command = with_state_flags(spec, command) if state
    ["sh", "-c", wrapper(spec), "shotgun-agent", *command]
  end

  # @return [Array<String>] command with spec's state_flags after its binary
  #   (the agent's name when it has no binary check)
  def self.with_state_flags(spec, command)
    binary = spec.binary || spec.name
    return command unless spec.state_flags && !command.empty? && File.basename(command.first) == binary

    [command.first, *spec.state_flags, *command.drop(1)]
  end

  # @param spec [Spec]  @return [String] the wrapper script
  def self.wrapper(spec)
    bin = Shellwords.escape(spec.binary)
    <<~SH
      if ! command -v #{bin} >/dev/null 2>&1; then
        echo "shotgun: the #{spec.name} agent needs #{bin} on PATH and this image has none; rebuild the default image from container/ or install it in yours (docs/profiles.md, Agents)" >&2
        exit 127
      fi
      #{spec.setup}
      exec "$@"
    SH
  end

  # Podman flags for the agent: its session-only home (a tmpfs owned by the
  # image's user) and its environment. Empty for pi. They go into Launch's
  # base argv, so every profile carries them.
  # @param spec [Spec, nil]  @return [Array<String>]
  def self.args(spec)
    return [] if spec.nil?

    [*(["--tmpfs", "#{spec.home}:#{HOME_OPTIONS}"] if spec.home),
     *spec.env.flat_map { |var, value| ["-e", "#{var}=#{value}"] }]
  end

  # rw: the agent writes here; exec: agents unpack helpers into their home
  # (Codex's bundled bubblewrap); U: chown to the image's user (dev), which a
  # plain tmpfs would leave owned by root; 0700 like a real home dir.
  HOME_OPTIONS = "rw,exec,nosuid,nodev,mode=0700,U"
end
