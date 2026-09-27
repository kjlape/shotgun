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
      gui = Shotgun::GUILaunch.gui_args(launch)
      compose = compose_args(launch.repo_launch)

      # compose = base + insertions before image; gui = base + insertions before image.
      # Union, preserving order, deduplicated: keep every distinct arg; flag/value pairs
      # already present are not re-added.
      image = launch.repo_launch.image || Shotgun::Launch::DEFAULT_IMAGE
      out = []
      seen_command = false
      [gui, compose].each do |argv|
        argv.each_with_index do |arg, i|
          next if arg == image
          if arg == "--"
            seen_command = true
            break # skip command tail from the first argv; take it from compose (identical)
          end
          out << arg unless out.include?(arg)
        end
        break if seen_command
      end
      base = Shotgun::Launch.podman_args(launch.repo_launch)
      cmd_tail = base[(base.index(image) + 1)..] || []
      out + cmd_tail
    end
  end
end
