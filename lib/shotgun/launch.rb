require_relative "error"

RepoLaunch = Struct.new(:repo_dir, :state_volume, :image, :command, keyword_init: true)

class Shotgun::Launch
  DEFAULT_IMAGE = "localhost/shotgun-agent:latest"

  # PodmanArgs emits: podman run --rm -it --userns=keep-id
  #   -v <repo_dir>:/workspace:Z -v <state_volume>:/home/dev/.pi -w /workspace
  #   <image> -- <command>. Exactly these mounts — never $HOME, never a socket.
  # @param launch [RepoLaunch]
  # @return [Array<String>]
  def self.podman_args(launch)
    image = launch.image || DEFAULT_IMAGE
    repo = File.expand_path(launch.repo_dir)
    args = [
      "podman", "run", "--rm", "-it", "--userns=keep-id",
      "-v", "#{repo}:/workspace:Z",
      "-v", "#{launch.state_volume}:/home/dev/.pi",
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
end
