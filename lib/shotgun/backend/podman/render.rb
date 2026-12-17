# Podman backend, rendering a Sandbox into podman argv: render,
# engine_summary_lines, state_summary_line, mounts_report.
#
# Only the Sandbox → RepoLaunch mapping lives here. The argv itself is still
# built by the unchanged Launch, ComposeLaunch and GUILaunch, so every podman
# flag, label and option string stays byte for byte what it was (D14).
module Shotgun::Backend::Podman
  # Podman's argv for the sandbox, by what it grants: a nested engine and the
  # gui socket → gui-compose, a nested engine → compose, the gui socket →
  # gui, else the base repo argv. Pure (gui reads the Wayland socket from
  # ENV, as GUILaunch always has).
  # @param spec [Shotgun::Sandbox::Spec]
  # @return [Array<String>]
  # @raise [Shotgun::Error] from Mask.args (a ':' or ',' podman can't bind) or
  #   GUILaunch.gui_args (no Wayland socket)
  def self.render(spec)
    launch = repo_launch(spec)
    if spec.nested_engine && spec.gui
      Shotgun::ComposeLaunch.gui_compose_args(gui_launch(launch))
    elsif spec.nested_engine
      Shotgun::ComposeLaunch.compose_args(launch)
    elsif spec.gui
      Shotgun::GUILaunch.gui_args(gui_launch(launch))
    else
      Shotgun::Launch.podman_args(launch)
    end
  end

  # The summary lines that say how podman keeps the sandbox's grants.
  # @param spec [Shotgun::Sandbox::Spec]
  # @return [Array<String>]
  def self.engine_summary_lines(spec)
    spec.nested_engine ? ["nested engine: podman (in-sandbox)"] : []
  end

  # @param spec [Shotgun::Sandbox::Spec]
  # @return [String] the summary line naming the agent-state volume
  def self.state_summary_line(spec)
    "agent state: #{Shotgun::Slug.state_volume(spec.agent_state_repo)}"
  end

  # What argv mounts, as records and events report it. Secret overlays are
  # counted, not listed: the shared empty file and every writable entry's
  # own session file (Mask.place_overlays) are left out.
  # @param spec [Shotgun::Sandbox::Spec]  @param argv [Array<String>] render's
  # @return [Array<Hash>] Lifecycle.mounts' list
  def self.mounts_report(spec, argv)
    Shotgun::Lifecycle.mounts(argv, image: spec.image || Shotgun::Launch::DEFAULT_IMAGE,
                                    source: [spec.mask_source, *spec.masks.map(&:source)])
  end

  # Podman-internal: the RepoLaunch Launch/ComposeLaunch/GUILaunch take.
  # Names the session volume (the workspace handle) and the state volume,
  # labels the container with the session id, and asks this backend's key
  # transport for the signing key's run flags.
  # @param spec [Shotgun::Sandbox::Spec]
  # @return [RepoLaunch]
  def self.repo_launch(spec)
    RepoLaunch.new(
      repo_dir: spec.workspace.repo,
      state_volume: Shotgun::Slug.state_volume(spec.agent_state_repo),
      image: spec.image,
      command: spec.command,
      extra_mounts: spec.binds.map { |bind| extra_mount(bind) },
      workspace_volume: (spec.workspace.handle if spec.workspace.git),
      labels: {Shotgun::Session::LABEL => spec.session_id},
      masks: spec.masks,
      mask_source: spec.mask_source,
      egress: spec.egress,
      agent: spec.agent,
      state: spec.state_dir,
      limits: spec.limits,
      key_args: (key_transport.args(spec.session_id) if spec.signing)
    )
  end

  # A Bind as Launch's [host, at(, options)] extra mount. Options carry
  # podman's SELinux labelling: whitelisted paths and a writable git common
  # dir take Launch's shared "z" default (other sandboxes and the host keep
  # using them); git mode's read-only common dir is relabelled shared like
  # /host ("ro,z"); guards and forwarded config bind without a relabel; a
  # session's own file is relabelled ("ro,z"): Shotgun owns it, so that
  # costs nothing, and without it SELinux keeps the sandbox out of
  # ~/.local/state.
  # @param bind [Shotgun::Sandbox::Bind]
  # @return [Array<String>]
  def self.extra_mount(bind)
    case bind.origin
    when :whitelist then [bind.host, bind.at]
    when :git_common_dir then bind.mode == :ro ? [bind.host, bind.at, "ro,z"] : [bind.host, bind.at]
    when :git_guard, :forward then [bind.host, bind.at, bind.mode.to_s]
    when :session_file then [bind.host, bind.at, "#{bind.mode},z"]
    else raise ArgumentError, "unknown bind origin #{bind.origin.inspect}"
    end
  end

  # @param launch [RepoLaunch]
  # @return [GUILaunch] socket and runtime dir resolved from ENV, no X11
  def self.gui_launch(launch)
    GUILaunch.new(repo_launch: launch, wayland_display: nil, xdg_runtime_dir: nil, allow_x11: false)
  end
  private_class_method :repo_launch, :extra_mount, :gui_launch
end
