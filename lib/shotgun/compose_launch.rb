require_relative "launch"

class Shotgun::ComposeLaunch
  NESTED_DOCKER_HOST = "unix:/run/user/dev/podman/podman.sock"

  # Adds, to the base repo launch:
  #   --device /dev/fuse
  #   --security-opt seccomp=unconfined   (nested storage needs it; NOT --privileged)
  #   -e DOCKER_HOST=unix:/run/user/dev/podman/podman.sock  (agent tooling → nested engine only)
  # Storage/config lives in the image, not flags. Never passes any host socket path.
  # @param launch [RepoLaunch]
  # @return [Array<String>]
  def self.compose_args(launch)
    Shotgun::Launch.podman_args(launch).tap do |args|
      run_flags_at = args.index(launch.image || Shotgun::Launch::DEFAULT_IMAGE)
      extra = [
        "--device", "/dev/fuse",
        "--security-opt", "seccomp=unconfined",
        "-e", "DOCKER_HOST=#{NESTED_DOCKER_HOST}"
      ]
      args.insert(run_flags_at, *extra)
    end
  end
end
