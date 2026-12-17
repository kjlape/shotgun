require_relative "error"
require_relative "mask"
require_relative "egress"
require_relative "agent"
require_relative "state_broker"
require_relative "limits"

# extra_mounts: [[host_path, container_path(, options)], ...] from Paths.mounts
#   and GitDir; options default to "z"
# workspace_volume: git mode's per-session volume (Session.volume); when set,
#   the repo is bound read-only at /host and this volume is /workspace
# labels: {key => value} container labels, e.g. {Session::LABEL => id}
#   (every launch carries its session id; see Session)
# masks: [Mask::Entry] secret files/dirs in the repo to cover with empty
#   read-only overlays (Mask.resolve); mask_source: the empty host file they
#   bind (Paths.mask_source), needed when any entry is a file
# egress: the Egress::Policy; when enabled, the sandbox joins its internal
#   network and gets the proxy variables (Egress.args)
# agent: the Agent::Spec being launched; its session-only home and
#   environment (Agent.args) go into the base argv. nil: none (pi's are empty)
# state: the session's agent-state dir (Paths.state_dir_path) when the
#   agent-state channel is on, mounted read-only (StateBroker.args); nil: off
# limits: the Limits::Set (memory, CPUs, pids) for the container; nil: none
#   set (podman's defaults; Plan always sets them)
# key_args: the key transport's run flags for the agent signing key
#   (KeyTransport args(id)); nil without signing
# Podman-internal: built by `Backend::Podman.render`
RepoLaunch = Struct.new(:repo_dir, :state_volume, :image, :command, :extra_mounts,
                        :workspace_volume, :labels, :masks, :mask_source, :egress, :agent, :state,
                        :limits, :key_args, keyword_init: true)

class Shotgun::Launch
  DEFAULT_IMAGE = "localhost/shotgun-agent:latest"
  # the image's dev uid/gid (container/Containerfile); keep-id maps the host
  # user onto it so repo files keep their ownership
  AGENT_UID = 65535
  KEEP_ID = "--userns=keep-id:uid=#{AGENT_UID},gid=#{AGENT_UID}"
  # No capability in the sandbox, and no way to gain one: without these, a
  # setuid-root binary in the image (a repo's own image may ship any) runs as
  # container root with podman's default bounding set. dev holds no
  # capability either way, and unprivileged user namespaces (bubblewrap,
  # Codex's and Claude Code's own sandboxes) need none, so nothing is lost.
  # Only the profiles without a nested engine can have them: that engine's
  # rootless setup runs setuid newuidmap/newgidmap (see ComposeLaunch).
  HARDENING = ["--cap-drop=all", "--security-opt", "no-new-privileges"].freeze

  # PodmanArgs emits: podman run --rm -i [-t] --userns=keep-id:uid=65535,gid=65535
  #   --cap-drop=all --security-opt no-new-privileges
  #   -v <repo_dir>:/workspace:z -v <state_volume>:/home/dev/.pi
  #   [-v <host>:<container>:<options> per extra mount] -w /workspace <image> <command>.
  #   Exactly these mounts — never $HOME, never a socket. The repo gets the
  #   shared SELinux label (:z), not the private one (:Z): a private label
  #   belongs to one container, so a second session on the repo — or a session
  #   on the main checkout while a worktree sandbox shares its .git — would
  #   relabel it and cut the earlier session off. The tradeoff is that any
  #   container may read and write the repo as far as SELinux goes; the mount list, not
  #   the label, is what keeps other sandboxes out of it. Extra mounts default
  #   to shared :z so a whitelisted ~/.bundle stays usable by the host and
  #   other sandboxes; GitDir.guards pass their own (ro/rw, no relabel).
  #   -i always, so piped stdin and its EOF reach the command; -t only when
  #   both stdin and stdout are TTYs (podman refuses a tty on a piped stdin).
  #   Labels (--label k=v, the session id) follow the workspace mounts.
  #   Git mode (workspace_volume set) swaps the repo bind for
  #   -v <repo_dir>:/host:ro,z -v <workspace_volume>:/workspace:
  #   nothing of the host repo is writable, and the shared z (not Z) keeps
  #   parallel sessions on one repo from relabeling each other out of it.
  #   Masked secrets (Mask.args) come last, under the repo's mount point —
  #   /workspace, or /host in git mode, whose clone holds only tracked files.
  #   Every other profile builds on this argv, so they all carry them.
  #   The egress allowlist's network, DNS and proxy flags (Egress.args) come
  #   next, for the same reason: compose, gui and gui-compose inherit them,
  #   and nested containers sit inside the network they set.
  #   Resource limits (Limits.args: --memory/--memory-swap, --cpus,
  #   --pids-limit) follow them for the same reason: every profile carries
  #   them, and a nested container's cgroup sits below the sandbox's, so the
  #   kernel charges it to these limits.
  #   The agent signing key's flags (key_args, from KeyTransport) follow the
  #   agent's own: every profile's sandbox gets them. They name where the
  #   transport mounts the key, never the key itself.
  # @param launch [RepoLaunch]
  # @param hardening [Array<String>] on unless the caller drops it, which
  #   only ComposeLaunch does (with [])
  # @return [Array<String>]
  def self.podman_args(launch, hardening: HARDENING)
    image = launch.image || DEFAULT_IMAGE
    repo = File.expand_path(launch.repo_dir)
    flags = ["--rm", "-i"]
    flags << "-t" if interactive?
    args = [
      "podman", "run", *flags, KEEP_ID, *hardening,
      *workspace_args(repo, launch),
      *(launch.labels || {}).flat_map { |k, v| ["--label", "#{k}=#{v}"] },
      "-v", "#{launch.state_volume}:/home/dev/.pi",
      *(launch.extra_mounts || []).flat_map { |host, target, opts = "z"| ["-v", "#{host}:#{target}:#{opts}"] },
      *Shotgun::Mask.args(launch.masks || [], root: launch.workspace_volume ? "/host" : "/workspace",
                                              source: launch.mask_source),
      *Shotgun::Egress.args(launch.egress),
      *Shotgun::Agent.args(launch.agent),
      *(launch.key_args || []),
      *Shotgun::StateBroker.args(launch.state),
      *Shotgun::Limits.args(launch.limits),
      "-w", "/workspace",
      image
    ]
    # podman takes everything after the image as the command; no -- separator
    # (a post-image "--" is treated as a literal command by the OCI runtime)
    unless launch.command.nil? || launch.command.empty?
      args.concat(launch.command)
    end
    args
  end

  # @return [Array<String>] the /workspace (and in git mode /host) mounts
  def self.workspace_args(repo, launch)
    return ["-v", "#{repo}:/workspace:z"] unless launch.workspace_volume

    ["-v", "#{repo}:/host:ro,z", "-v", "#{launch.workspace_volume}:/workspace"]
  end

  # True when the run is interactive (both ends are TTYs)
  def self.interactive?
    $stdin.tty? && $stdout.tty?
  end
end
