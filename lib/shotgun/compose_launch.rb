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
module Shotgun
  class ComposeLaunch
    # GUI flags + nested-engine flags on the base argv, deduplicated.
    # @param launch [GUILaunch]  @return [Array<String>]
    def self.gui_compose_args(launch)
      compose = compose_args(launch.repo_launch)
      image = launch.repo_launch.image || Shotgun::Launch::DEFAULT_IMAGE

      base = Shotgun::Launch.podman_args(launch.repo_launch)
      gui = Shotgun::GUILaunch.gui_args(launch)
      # gui extras are the args inserted before the image: gui[base_prefix_len...gui.index(image)]
      gui_extras = gui[base.index(image)...gui.index(image)] || []

      at = compose.index(image)
      # dedup pairwise: insert (flag, value) pairs whose value isn't already present;
      # repeated flags like -v / -e are legitimate with distinct values
      inserted = []
      gui_extras.each_cons(2) do |flag, value|
        next if compose.include?(value) || inserted.include?(value)

        inserted << flag << value
      end
      compose.insert(at, *inserted)
      compose
    end
  end
end
