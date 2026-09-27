require_relative "launch"

class Shotgun::ComposeLaunch
  NESTED_DOCKER_HOST = "unix:/run/user/dev/podman/podman.sock"

  # uid/gid maps that let the *nested* rootless engine work:
  #   sandbox uid 1000 (dev)  <-> host user's uid   (repo files keep ownership)
  #   sandbox uid 65537..131072 <-> host user's subuid range — this is what
  #   nested newuidmap writes (1..65536 -> 65537..131072); keep-id alone maps
  #   one uid and nested engines fail with EPERM on uid_map (see podman#15419)
  UID_MAPS = [
    ["--uidmap", "1000:0:1"], ["--gidmap", "1000:0:1"],
    ["--uidmap", "65537:1:65536"], ["--gidmap", "65537:1:65536"]
  ].freeze

  # Adds, to the base repo launch:
  #   --uidmap/--gidmap range maps (replaces --userns=keep-id)
  #   --device /dev/fuse
  #   --security-opt seccomp=unconfined   (nested storage needs it; NOT --privileged)
  #   -e DOCKER_HOST=unix:/run/user/dev/podman/podman.sock  (agent tooling → nested engine only)
  # Storage/config lives in the image, not flags. Never passes any host socket path.
  # @param launch [RepoLaunch]
  # @return [Array<String>]
  def self.compose_args(launch)
    args = Shotgun::Launch.podman_args(launch)
    keep_id_at = args.index("--userns=keep-id") || args.index("--userns")
    raise Shotgun::Error, "base argv missing --userns" if keep_id_at.nil?

    if args[keep_id_at] == "--userns"
      args.slice!(keep_id_at, 2) # drop --userns keep-id (two-token form)
    else
      args.slice!(keep_id_at, 1) # drop --userns=keep-id (single-token form)
    end
    run_flags_at = args.index(launch.image || Shotgun::Launch::DEFAULT_IMAGE)
    extra = [
      UID_MAPS.flatten,
      "--device", "/dev/fuse",
      "--security-opt", "seccomp=unconfined",
      "-e", "DOCKER_HOST=#{NESTED_DOCKER_HOST}"
    ].flatten
    args.insert(run_flags_at, *extra)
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
