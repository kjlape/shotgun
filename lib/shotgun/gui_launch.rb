require_relative "launch"

GUILaunch = Struct.new(:repo_launch, :wayland_display, :xdg_runtime_dir, :allow_x11,
                       keyword_init: true)

class Shotgun::GUILaunch
  # the image's XDG_RUNTIME_DIR (container/Containerfile). The socket goes into
  # it rather than XDG_RUNTIME_DIR moving to the socket: the nested engine in
  # gui-compose keeps its runroot and netns state there.
  SANDBOX_RUNTIME_DIR = "/run/user/dev"

  # The base argv (Launch.podman_args, hardening included) plus the extras.
  # @param launch [GUILaunch]  @return [Array<String>]
  # @raise [Shotgun::Error] when no Wayland socket is named
  def self.gui_args(launch)
    base = Shotgun::Launch.podman_args(launch.repo_launch)
    base.insert(base.index(launch.repo_launch.image || Shotgun::Launch::DEFAULT_IMAGE), *extras(launch))
  end

  # What gui adds, as flag, value pairs:
  #   -e WAYLAND_DISPLAY=<name> -e XDG_RUNTIME_DIR=SANDBOX_RUNTIME_DIR
  #   -v <host socket>:SANDBOX_RUNTIME_DIR/<name>
  #   The host socket is $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY, or $WAYLAND_DISPLAY
  #   itself when it is an absolute path; <name> is its basename.
  #   -v /tmp/.X11-unix:/tmp/.X11-unix:ro            (only when allow_x11)
  # The Wayland socket is a documented hole (input/clipboard/surfaces);
  # the guarantee stays "cannot see other repos." Do not attempt brokered isolation.
  # @param launch [GUILaunch]  @return [Array<String>]
  # @raise [Shotgun::Error] when no Wayland socket is named
  def self.extras(launch)
    wayland = launch.wayland_display || ENV["WAYLAND_DISPLAY"] or
      raise Shotgun::Error, "gui profile: WAYLAND_DISPLAY is not set"
    socket =
      if wayland.start_with?("/")
        wayland
      else
        runtime = launch.xdg_runtime_dir || ENV["XDG_RUNTIME_DIR"] or
          raise Shotgun::Error, "gui profile: XDG_RUNTIME_DIR is not set"
        File.join(runtime, wayland)
      end
    name = File.basename(socket)

    extra = [
      "-e", "WAYLAND_DISPLAY=#{name}",
      "-e", "XDG_RUNTIME_DIR=#{SANDBOX_RUNTIME_DIR}",
      "-v", "#{socket}:#{File.join(SANDBOX_RUNTIME_DIR, name)}"
    ]
    extra += ["-v", "/tmp/.X11-unix:/tmp/.X11-unix:ro"] if launch.allow_x11
    extra
  end
end
