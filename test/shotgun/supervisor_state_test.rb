require_relative "../test_helper"
require "fileutils"
require "json"
require "open3"
require "shellwords"
require "socket"
require "tmpdir"

# A supervisor (herdr, a workflow runner, fleetd, ...) keeps keys, state and control sockets
# under the host user's home and runtime dir. A sandbox it launches must not
# see any of them: no bind mount, whitelist entry, forwarded config or env
# value may name them, in any profile, in git mode, or headless. Shotgun knows
# no supervisor by name except herdr (Paths::PROTECTED_DIRS); the rest stay out
# because nothing under $HOME is mounted unless the user approves it, and a
# headless launch never approves. $HOME is a tmpdir throughout.
class Shotgun::SupervisorStateTest < Minitest::Test
  PROFILES = %w[repo compose gui gui-compose].freeze

  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    @runtime = File.join(@tmp, "run")
    @repo = File.join(@home, "dev", "client")
    @old_env = ENV.to_h.slice("HOME", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR")
    ENV.update("HOME" => @home, "WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => @runtime)
    @sockets = []

    # stand-ins: a supervisor state root, key store, config dirs and sockets
    @state = [
      File.join(@home, ".config", "runner"),
      File.join(@home, ".local", "state", "runner"),
      File.join(@home, ".config", "fleetd"),
      File.join(@home, ".config", "herdr"),
      File.join(@home, ".local", "state", "herdr")
    ]
    write(File.join(@home, ".config", "runner", "keys", "run.key"), "secret")
    write(File.join(@home, ".local", "state", "runner", "runs", "r1", "state.json"), "{}")
    write(File.join(@home, ".config", "fleetd", "key"), "secret")
    socket(File.join(@home, ".config", "runner", "runner.sock"))
    socket(File.join(@home, ".config", "herdr", "sessions", "work", "herdr.sock"))
    socket(File.join(@home, ".local", "state", "herdr", "herdr.sock"))
    socket(File.join(@runtime, "herdr.sock"))
    socket(File.join(@runtime, "wayland-0"))

    # forwarded agent config, so the harness forward is exercised too
    write(File.join(@home, ".pi", "agent", "auth.json"), "{}")
    write(File.join(@home, ".pi", "agent", "settings.json"), "{}")
    FileUtils.mkdir_p(File.join(@home, ".pi", "agent", "skills", "one"))

    FileUtils.mkdir_p(@repo)
    git("init", "-q", "-b", "main", @repo)
    git("-C", @repo, "commit", "-q", "--allow-empty", "-m", "init")
  end

  def teardown
    @sockets.each(&:close)
    ENV.update(@old_env)
    (%w[HOME WAYLAND_DISPLAY XDG_RUNTIME_DIR] - @old_env.keys).each { |k| ENV.delete(k) }
    FileUtils.rm_rf(@tmp)
  end

  def test_no_profile_mounts_or_names_supervisor_state
    PROFILES.each do |profile|
      pi_sandbox(%(profile = "#{profile}"\n))
      assert_unreachable Shotgun::Plan.for(@repo, []).argv, profile
    end
  end

  def test_git_mode_mounts_and_names_no_supervisor_state
    pi_sandbox("git = true\n")
    plan = Shotgun::Plan.for(@repo, [])
    refute_nil plan.session
    assert_unreachable plan.argv, "git mode"
  end

  def test_headless_launches_mount_and_name_no_supervisor_state
    # detection, not a pin, so a headless launch needs no approval
    {"repo" => {}, "compose" => {"compose.yml" => "services: {}\n"},
     "gui-compose" => {"compose.yml" => "services: {}\n", "app.desktop" => "[Desktop Entry]\n"}}.each do |profile, files|
      files.each { |name, text| File.write(File.join(@repo, name), text) }
      # each profile is a first launch, not a widening of the previous one
      FileUtils.rm_f(File.join(@home, Shotgun::Approval::STORE))
      _out, err, status = Open3.capture3(cli_env, exe, "--headless", @repo)
      assert_equal 0, status.exitstatus, err
      line = err.lines.find { |l| l.start_with?("shotgun: would run: ") } or flunk "no argv printed: #{err}"
      argv = Shellwords.split(line.delete_prefix("shotgun: would run: "))
      assert_unreachable argv, "headless #{profile}"
    end
  end

  def test_gui_binds_only_the_wayland_socket_from_the_runtime_dir
    pi_sandbox(%(profile = "gui"\n))
    sources = bind_sources(Shotgun::Plan.for(@repo, []).argv)
    assert_equal [File.join(@runtime, "wayland-0")], sources.select { |s| Shotgun::Paths.relative_to(s, @runtime) }
  end

  def test_whitelisting_herdr_state_is_refused
    FileUtils.mkdir_p(File.join(@home, ".ctl"))
    File.symlink(File.join(@home, ".config", "herdr"), File.join(@home, ".herdr-link"))
    ["~/.config/herdr", "~/.config/herdr/sessions/work/herdr.sock", "~/.local/state/herdr",
     "~/.local/state", "~/.config", "~/.herdr-link"].each do |entry|
      pi_sandbox(%(paths = ["#{entry}"]\n))
      error = assert_raises(Shotgun::Error, entry) { Shotgun::Plan.for(@repo, []) }
      assert_match(/protected path/, error.message, entry)
      _out, err, status = Open3.capture3(cli_env, exe, "--headless", @repo)
      assert_equal 2, status.exitstatus, "#{entry}: #{err}"
      refute_match(/would run/, err)
    end
  end

  # Other supervisors' dirs are not named by shotgun, so a whitelist entry is
  # a request like any other: it needs the user's approval, which a headless
  # launch never gives.
  def test_whitelisting_other_supervisor_state_needs_approval_and_aborts_headless
    ["~/.config/runner", "~/.config/runner/runner.sock", "~/.local/state/runner", "~/.config/fleetd"].each do |entry|
      pi_sandbox(%(paths = ["#{entry}"]\n))
      request = Shotgun::Plan.for(@repo, []).request
      refute_nil request, entry
      assert(request.lines.any? { |l| l.include?(entry) }, entry)

      _out, err, status = Open3.capture3(cli_env, exe, "--headless", @repo)
      assert_equal 75, status.exitstatus, "#{entry}: #{err}"
      refute_match(/would run/, err)
      reason = JSON.parse(err.lines.reverse.find { |l| l.start_with?("{") })
      assert_equal "request_not_approved", reason["reason"]
    end
    refute File.exist?(File.join(@home, Shotgun::Approval::STORE)), "an aborted launch saves nothing"
  end

  private

  # No bind source is, sits in or contains a stand-in (so neither $HOME nor
  # ~/.config nor ~/.local/state is mounted whole), and no argv element (env
  # values included) names one.
  def assert_unreachable(argv, label)
    sources = bind_sources(argv)
    refute_empty sources, label
    assert(sources.any? { |s| s.end_with?("/.pi/agent/auth.json") }, "#{label}: harness config is forwarded")
    sources.each do |source|
      refute_equal @home, source, "#{label}: $HOME is mounted"
      @state.each do |dir|
        clash = Shotgun::Paths.relative_to(source, dir) || Shotgun::Paths.relative_to(dir, source)
        refute clash, "#{label}: #{source} exposes #{dir}"
      end
      refute Shotgun::Paths.relative_to(File.join(@runtime, "herdr.sock"), source), "#{label}: #{source} exposes the runtime dir"
    end
    joined = argv.join("\n")
    [*@state, File.join(@runtime, "herdr.sock")].each do |dir|
      refute_includes joined, dir, "#{label}: argv names #{dir}"
    end
  end

  # host side of every -v/--volume and --mount source= in argv; named volumes
  # (no leading /) are skipped
  def bind_sources(argv)
    argv.each_cons(2).filter_map do |flag, value|
      case flag
      when "-v", "--volume" then value.split(":").first
      when "--mount" then value[/(?:^|,)(?:source|src)=([^,]+)/, 1]
      end
    end.select { |s| s.start_with?("/") }
  end

  def pi_sandbox(text)
    File.write(File.join(@repo, ".pi-sandbox"), text)
  end

  def write(path, text)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  # a real listening socket where the path fits sun_path; a plain file otherwise
  def socket(path)
    FileUtils.mkdir_p(File.dirname(path))
    @sockets << UNIXServer.new(path)
  rescue ArgumentError
    File.write(path, "")
  end

  def git(*args)
    system("git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args, exception: true)
  end

  def cli_env
    {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => @home, "WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => @runtime}
  end

  def exe
    File.expand_path("../../exe/shotgun", __dir__)
  end
end
