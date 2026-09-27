require_relative "launch"

class Shotgun::ComposeLaunch
  NESTED_DOCKER_HOST = "unix:/run/user/dev/podman/podman.sock"

  # uid/gid maps that let the *nested* rootless engine work. Two hard rules:
  #   1. Container ID 0 must be mapped — the outer podman creates an ID-mapped
  #      copy of image layers for the sandbox and fails with "container ID 0
  #      cannot be mapped to a host ID" otherwise.
  #   2. Everything the nested newuidmap writes must already be mapped here
  #      (podman#15419).
  # dev's sandbox uid is 65535 (image must agree) so the own-uid slot sits
  # OUTSIDE the id range nested containers need. Image layers use ids up to
  # 65534 ("nobody"), so the nested engine gets a contiguous sandbox 1..65534
  # (image /etc/subuid dev:1:65534): the hole a uid-1000 dev would punch
  # (newuidmap rejects ranges containing the user's own uid) would compress
  # nested container ids below 65534 and busybox's /home (65534:65534) would
  # fail to chown. Budget: 65535 of 65536 host subuids used; from_ids are
  # relative to the outer rootless userns (0 = own uid, 1.. = host subuids).
  DEV_UID = Shotgun::Launch::AGENT_UID
  NESTED_SUBUID_SIZE = 65534 # sandbox ids 1..65534
  UID_MAPS = [
    ["--uidmap", "#{DEV_UID}:0:1"],
    ["--gidmap", "#{DEV_UID}:0:1"],
    ["--uidmap", "0:1:1"],      ["--gidmap", "0:1:1"],
    ["--uidmap", "1:2:#{NESTED_SUBUID_SIZE}"],
    ["--gidmap", "1:2:#{NESTED_SUBUID_SIZE}"]
  ].freeze

  # Adds, to the base repo launch:
  #   --uidmap/--gidmap range maps (replaces --userns=keep-id)
  #   --device /dev/fuse --device /dev/net/tun
  #   --security-opt seccomp=unconfined   (nested storage needs it; NOT --privileged)
  #   --security-opt unmask=all  (proc/sysfs are FS_USERNS_MOUNT_RESTRICTED: the
  #     kernel only allows mounting them in a userns when an instance is fully
  #     visible in the current mount ns — podman's default /proc masking breaks
  #     the nested engine's container mounts)
  #   -e DOCKER_HOST=unix:/run/user/dev/podman/podman.sock  (agent tooling → nested engine only)
  # Storage/config lives in the image, not flags. Never passes any host socket path.
  # @param launch [RepoLaunch]
  # @return [Array<String>]
  def self.compose_args(launch)
    args = Shotgun::Launch.podman_args(launch)
    keep_id_at = args.index(Shotgun::Launch::KEEP_ID) || args.index("--userns")
    raise Shotgun::Error, "base argv missing --userns" if keep_id_at.nil?

    if args[keep_id_at] == "--userns"
      args.slice!(keep_id_at, 2) # drop --userns keep-id (two-token form)
    else
      args.slice!(keep_id_at, 1) # drop --userns=keep-id:... (single-token form)
    end
    run_flags_at = args.index(launch.image || Shotgun::Launch::DEFAULT_IMAGE)
    extra = [
      UID_MAPS.flatten,
      "--device", "/dev/fuse",
      "--device", "/dev/net/tun",
      "--security-opt", "seccomp=unconfined",
      "--security-opt", "unmask=all",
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
