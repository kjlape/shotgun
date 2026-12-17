require_relative "error"
require_relative "paths"
require_relative "git_dir"
require_relative "state_broker"
require_relative "gui_launch"

# What a launch's sandbox must be, said in guarantees rather than in any
# engine's flags: which host paths are writable or read-only and why, what is
# masked, the egress policy, the limits, the agent's home and env, the state
# channel, and whether a nested engine, the gui socket or a signing key is
# granted. Plan builds one; a backend's render turns it into its own launch
# (Backend::Podman.render → podman argv). No option strings, SELinux labels,
# volume names or podman flags belong here: a second backend implements
# render against this description without reading a podman flag.
#
# Functional core: pure data and one pure mapping (binds).
module Shotgun::Sandbox
  # The in-sandbox layout every backend reproduces (D10): the repo (or git
  # mode's private clone) at workspace, git mode's read-only repo at host,
  # the agent's home, the agent-state channel and the gui runtime dir. The
  # constants keep their values and homes; this names them as one contract.
  LAYOUT = {
    workspace: Shotgun::GitDir::WORKSPACE,
    host: "/host",
    home: Shotgun::Paths::SANDBOX_HOME,
    state: Shotgun::StateBroker::SANDBOX_DIR,
    runtime: Shotgun::GUILaunch::SANDBOX_RUNTIME_DIR
  }.freeze

  # One host path made visible in the sandbox.
  # host: the host path; at: where the sandbox sees it
  # mode: :ro or :rw, what the sandbox may do to it
  # origin: why it is there — :whitelist (.pi-sandbox paths under ~),
  #   :git_common_dir (a linked worktree's common git dir), :git_guard (the
  #   pinned .git and its read-only hooks/config), :forward (the agent's
  #   vetted read-only config, Harness), :session_file (a read-only copy
  #   Shotgun wrote for this session alone, Paths.session_files: the
  #   filtered Claude Code settings; the backend may relabel it, nothing
  #   else uses it)
  Bind = Struct.new(:host, :at, :mode, :origin, keyword_init: true)

  # repo: the host repo, expanded
  # git: false → the repo is bound writable at LAYOUT[:workspace]; true → the
  #   repo is read-only at LAYOUT[:host] and the session's own workspace
  #   (handle, the backend's name for it) is at LAYOUT[:workspace]
  # handle: the git-mode workspace the backend minted at planning (D13); nil
  #   without git
  Workspace = Struct.new(:repo, :git, :handle, keyword_init: true)

  # session_id: the session the sandbox belongs to
  # workspace: the Workspace
  # agent_state_repo: the repo whose persistent agent state the sandbox gets
  #   (at LAYOUT[:home]/.pi); the backend names its storage
  # binds: [Bind], in mount order
  # masks: [Mask::Entry] secret files/dirs covered with empty read-only
  #   overlays under the repo's mount point, or (Entry#writable) with the
  #   session's own writable file at Entry#source; mask_source: the empty
  #   host file a read-only file mask binds, nil when none is
  # egress: the Egress::Policy (enabled: only the allowlist is reachable)
  # agent: the Agent::Spec (its session-only home and env)
  # state_dir: the host's agent-state dir, read-only at LAYOUT[:state]; nil
  #   when the channel is off
  # limits: the Limits::Set the sandbox runs under
  # signing: whether the backend's key transport hands the session a signing
  #   key
  # nested_engine: a container engine runs inside (compose, gui-compose)
  # gui: the host's Wayland socket is handed in (gui, gui-compose)
  # command: argv run in LAYOUT[:workspace]
  # image: a Podman-only option, not a neutral concept (pitch Rabbit Hole
  #   "making images generic"): the .pi-sandbox image or the built repo
  #   image; nil is the backend's default. Other backends ignore it; requiring
  #   the image contract is Guarantees' job.
  Spec = Struct.new(:session_id, :workspace, :agent_state_repo, :binds, :masks, :mask_source, :egress, :agent,
                    :state_dir, :limits, :signing, :nested_engine, :gui, :command, :image,
                    keyword_init: true)

  # Maps Plan's existing mount shapes to Binds, in today's mount order:
  # whitelist, git common dir, guards, forward (a forwarded file Shotgun
  # wrote under the session's own files dir is a :session_file).
  # @param mounts [Array<Array(String, String)>] Paths.mounts' [host, at]
  #   pairs (writable)
  # @param git_mount [Array(String, String), nil] GitDir.mount's [host, at]
  # @param guards [Array<Array(String, String, String)>] GitDir.guards'
  #   [host, at, "ro"|"rw"]
  # @param forward [Array<Array(String, String, String)>] Harness' [host, at,
  #   "ro"]
  # @param git [Boolean] git mode: the common dir is then read-only, as the
  #   whole host repo is
  # @param session_files [String, nil] the session's own files dir
  #   (Paths.session_files_path)
  # @return [Array<Bind>]
  def self.binds(mounts:, git_mount:, guards:, forward:, git:, session_files: nil)
    [
      *mounts.map { |host, at| Bind.new(host: host, at: at, mode: :rw, origin: :whitelist) },
      *([Bind.new(host: git_mount[0], at: git_mount[1], mode: git ? :ro : :rw, origin: :git_common_dir)] if git_mount),
      *guards.map { |host, at, opts| Bind.new(host: host, at: at, mode: opts.to_sym, origin: :git_guard) },
      *forward.map do |host, at, _opts|
        own = session_files && File.dirname(host) == session_files
        Bind.new(host: host, at: at, mode: :ro, origin: own ? :session_file : :forward)
      end
    ]
  end
end
