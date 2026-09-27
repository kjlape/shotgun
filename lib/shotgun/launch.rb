require_relative "error"

# extra_mounts: [[host_path, container_path(, options)], ...] from Paths.mounts
#   and GitDir; options default to "z"
RepoLaunch = Struct.new(:repo_dir, :state_volume, :image, :command, :extra_mounts, keyword_init: true)

class Shotgun::Launch
  DEFAULT_IMAGE = "localhost/shotgun-agent:latest"
  # the image's dev uid/gid (container/Containerfile); keep-id maps the host
  # user onto it so repo files keep their ownership
  AGENT_UID = 65535
  KEEP_ID = "--userns=keep-id:uid=#{AGENT_UID},gid=#{AGENT_UID}"

  # PodmanArgs emits: podman run --rm -i [-t] --userns=keep-id:uid=65535,gid=65535
  #   -v <repo_dir>:/workspace:Z -v <state_volume>:/home/dev/.pi
  #   [-v <host>:<container>:<options> per extra mount] -w /workspace <image> <command>.
  #   Exactly these mounts — never $HOME, never a socket. Extra mounts default
  #   to shared :z so a whitelisted ~/.bundle stays usable by the host and
  #   other sandboxes; GitDir.guards pass their own (ro/rw, no relabel).
  #   -i always, so piped stdin and its EOF reach the command; -t only when
  #   both stdin and stdout are TTYs (podman refuses a tty on a piped stdin).
  # @param launch [RepoLaunch]
  # @return [Array<String>]
  def self.podman_args(launch)
    image = launch.image || DEFAULT_IMAGE
    repo = File.expand_path(launch.repo_dir)
    flags = ["--rm", "-i"]
    flags << "-t" if interactive?
    args = [
      "podman", "run", *flags, KEEP_ID,
      "-v", "#{repo}:/workspace:Z",
      "-v", "#{launch.state_volume}:/home/dev/.pi",
      *(launch.extra_mounts || []).flat_map { |host, target, opts = "z"| ["-v", "#{host}:#{target}:#{opts}"] },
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

  # True when the run is interactive (both ends are TTYs)
  def self.interactive?
    $stdin.tty? && $stdout.tty?
  end
end
