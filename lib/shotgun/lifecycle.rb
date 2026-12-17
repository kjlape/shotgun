require "json"
require "fileutils"
require "time"
require_relative "error"
require_relative "session"

# The machine-readable side of a session (enhancements/archive/
# machine-readable-session-lifecycle.md): what a supervisor reads while a
# launch runs (Events, the --events file), the exit record and reason a
# session ends with, the state `shotgun sessions` reports, and the stop/kill
# request `shotgun stop|kill` leaves for the launcher.
#
# Durable state is files next to the session's record in
# ~/.config/shotgun/sessions/<repo slug>/ (a PROTECTED_DIRS entry, so the
# agent can't write any of it), each written once and never rewritten, so
# nothing here races deliver's record updates:
#   <id>.json  the record (Session), with Lifecycle.launch_fields
#   <id>.exit  the exit record, first writer wins (the launcher; `shotgun
#              stop` only when the launcher is gone)
#   <id>.stop  "stop" or "kill": `shotgun stop|kill` asked for it, so the
#              launcher reports that reason, or doesn't start at all
# Liveness comes from podman (the container's Session::LABEL label) and the
# launcher's pid; nothing writes a "running" mark that could go stale.
class Shotgun::Lifecycle
  # Bumped only on an incompatible change. Fields and event types are added
  # freely; a consumer ignores what it doesn't know.
  SCHEMA = 1

  # Shotgun's own exit statuses. Anything else is the agent's, passed
  # through: the exit record's reason tells the two apart, since an agent may
  # exit 2, 3 or 75 itself.
  EXIT_REFUSED = 2          # usage error, validation refusal, declined approval, id in use
  EXIT_LAUNCH_FAILED = 3    # podman missing or failing (pull, build, proxy, podman run's 125)
  EXIT_APPROVAL_REQUIRED = Shotgun::ApprovalRequired::EXIT_CODE # 75, headless only
  # podman run's own "the error is with podman itself"
  PODMAN_ERROR = 125
  # what a launcher reports when a stop/kill came before the container did
  STOP_CODES = {"stop" => 128 + 15, "kill" => 128 + 9}.freeze

  # The reason classes an exit record carries:
  #   agent_exited       the container ended by itself; exit_code is its status
  #   stopped / killed   `shotgun stop|kill` ended it
  #   interrupted        the launcher got SIGHUP/SIGTERM and stopped it
  #   approval_required  headless, and something needs a human (exit 75)
  #   refused            usage, validation, declined approval, id in use (2)
  #   launch_failed      podman couldn't run the session: missing, a failed
  #                      pull, build or egress proxy, podman run's own 125;
  #                      or the session record couldn't be written (3)
  #   dry_run            SHOTGUN_NO_LAUNCH: nothing ran
  REASONS = %w[agent_exited stopped killed interrupted approval_required refused launch_failed dry_run].freeze
  STOP_MODES = %w[stop kill].freeze
  # how long `shotgun stop` waits for the launcher to record the end
  LAUNCHER_WAIT = 15

  # The --events stream: one JSON object per line, flushed as written.
  # Every line has "event", "schema", "time" and "session_id" (nil only when
  # a launch is refused before it has one). Thread-safe: the container-id
  # watcher writes from its own thread.
  class Events
    # Opens the file a supervisor named (appending; created 0600). It is
    # refused inside the repo, where the agent could write fake events of
    # its own. /dev/fd/<n> names a descriptor the supervisor passed in.
    # @param path [String, nil]  @param repo [String]
    # @return [Events] a no-op stream when path is nil
    # @raise [Shotgun::Error] when the file is inside the repo or can't be opened
    def self.open(path, repo:)
      return new(nil) if path.nil?
      raise Shotgun::Error, "--events needs a file" if path.empty?

      abs = File.expand_path(path)
      parent = (File.realpath(File.dirname(abs)) rescue File.dirname(abs))
      target = File.join(parent, File.basename(abs))
      root = (File.realpath(repo) rescue File.expand_path(repo))
      if target == root || target.start_with?("#{root}/")
        raise Shotgun::Error, "--events #{path}: refusing a file inside the repo (the agent can write there)"
      end

      new(File.open(abs, File::WRONLY | File::APPEND | File::CREAT, 0o600))
    rescue SystemCallError => e
      raise Shotgun::Error, "--events #{path}: #{e.message}"
    end

    def initialize(io)
      @io = io
      @lock = Mutex.new
      @io&.sync = true
    end

    def enabled?
      !@io.nil?
    end

    # @param event [String]  @param fields [Hash]
    def emit(event, fields = {})
      return unless @io

      line = JSON.generate({"event" => event, "schema" => SCHEMA, "time" => Time.now.utc.iso8601(3)}.merge(fields))
      @lock.synchronize { @io.puts(line) }
    rescue IOError, SystemCallError
      # a supervisor that closed its end loses the stream, not the session
      @io = nil
    end
  end

  # What the record (and the "launch" event) says about a launch, beyond
  # Session's id/repo/git/volume/branch/base/started.
  # @param plan [Plan]  @param container [String] the podman container name
  # @param pid [Integer] the launcher's pid (liveness for `sessions`/`stop`)
  # @return [Hash]
  def self.launch_fields(plan, container:, pid: Process.pid)
    egress = plan.egress
    fields = {
      "profile" => plan.profile,
      "detected_profile" => plan.detected_profile,
      "profile_source" => plan.profile_source,
      "git_source" => plan.git_source,
      "allowed_profiles" => plan.allowed_profiles,
      "agent" => plan.agent&.name,
      "image" => plan.image || Shotgun::Launch::DEFAULT_IMAGE,
      "container" => container,
      "pid" => pid,
      "pid_start" => start_time(pid),
      "state_volume" => Shotgun::Slug.state_volume(plan.repo_dir),
      "egress" => {
        "enabled" => egress&.enabled ? true : false,
        "source" => egress&.source,
        "network" => egress&.network,
        "hosts" => egress&.enabled ? egress.hosts : []
      },
      "limits" => Shotgun::Limits.to_h(plan.limits),
      "masked" => plan.masked.size,
      "masked_paths" => plan.masked,
      "mounts" => plan.mounts,
      # the backend that started it, which stop/deliver/clean go back
      # through; the podman keys above stay as they are (D7)
      "backend" => plan.backend.record(sandbox: container, workspace: plan.session&.fetch("volume"))
    }
    plan.signing ? fields.merge("signing" => plan.signing.to_record) : fields
  end

  # The bind mounts and volumes an argv gives the sandbox (every -v before
  # the image), except the secret overlays, which are counted, not listed.
  # @param argv [Array<String>]  @param image [String] the image slot
  # @param source [String, Array<String, nil>, nil] the overlays' host files
  #   (Paths.mask_source, writable entries' session files)
  # @return [Array<Hash>] {"type" => "bind"|"volume", "source", "target", "mode" => "ro"|"rw"}
  def self.mounts(argv, image:, source: nil)
    stop = argv.index(image) || argv.size
    argv[0...stop].each_cons(2).filter_map do |flag, value|
      next unless flag == "-v" || flag == "--volume"

      src, target, opts = value.split(":", 3)
      next if Array(source).include?(src)

      {"type" => src.start_with?("/") ? "bind" : "volume", "source" => src, "target" => target,
       "mode" => opts.to_s.split(",").include?("ro") ? "ro" : "rw"}
    end
  end

  # How a launch that ran podman ended.
  # @param status [Integer, nil] podman run's exit status (nil: never ran)
  # @param stop [String, nil] the stop request ("stop"/"kill"), if any
  # @param interrupted [Boolean] the launcher's own HUP/TERM teardown ran
  # @return [Array(String, Integer)] reason and shotgun's exit status
  def self.classify(status, stop: nil, interrupted: false)
    return ["launch_failed", EXIT_LAUNCH_FAILED] if status == PODMAN_ERROR && stop.nil? && !interrupted
    return [stop == "kill" ? "killed" : "stopped", status || STOP_CODES.fetch(stop)] if stop
    return ["interrupted", status] if interrupted

    ["agent_exited", status]
  end

  # @param launcher_gone [Boolean] `shotgun stop` wrote it, not the launcher:
  #   a missing container_id then doesn't mean no container ever ran
  # @return [Hash] the exit record: {"exit_code", "reason",
  #   "agent_exit_status" (nil when the agent never ran), "ended", and
  #   "message"/"container_id"/"launcher_gone" when known}
  def self.exit_record(code:, reason:, agent_status: nil, message: nil, container_id: nil, launcher_gone: false)
    {"exit_code" => code, "reason" => reason, "agent_exit_status" => agent_status,
     "ended" => Time.now.utc.iso8601,
     **({"message" => message} if message), **({"container_id" => container_id} if container_id),
     **({"launcher_gone" => true} if launcher_gone)}
  end

  # Writes <id>.exit once: the first writer wins and later ones are ignored.
  # @return [Boolean] whether this call wrote it
  def self.write_exit(dir, id, record)
    write_once(File.join(dir, "#{id}.exit"), JSON.pretty_generate(record) + "\n")
  end

  # @return [Hash, nil]
  def self.read_exit(dir, id)
    data = JSON.parse(File.read(File.join(dir, "#{id}.exit")))
    data if data.is_a?(Hash)
  rescue JSON::ParserError, SystemCallError
    nil
  end

  # Records a stop/kill request (kill replaces a pending stop).
  # @param mode [String] "stop" or "kill"
  def self.request_stop(dir, id, mode)
    path = File.join(dir, "#{id}.stop")
    tmp = "#{path}.#{Process.pid}.tmp"
    File.write(tmp, "#{mode}\n", perm: 0o600)
    File.rename(tmp, path)
  rescue SystemCallError => e
    raise Shotgun::Error, "cannot record the #{mode} request in #{dir}: #{e.message}"
  end

  # @return [String, nil] "stop", "kill", or nil
  def self.stop_request(dir, id)
    mode = File.read(File.join(dir, "#{id}.stop")).strip
    mode if STOP_MODES.include?(mode)
  rescue SystemCallError
    nil
  end

  # A session's state, from its record, its exit record, podman and the
  # launcher's pid:
  #   running    its container is up
  #   starting   no container yet and no exit record, launcher alive (image
  #              build, egress proxy, or the moment before podman run)
  #   delivered  git mode, ended and delivered
  #   ended      it has ended (exit record), or its launcher and container
  #              are both gone without one (the launcher was SIGKILLed)
  #   unknown    podman couldn't be asked and there is no exit record
  # @param running [Array<String>, nil] running session ids; nil: unknown
  # @param alive [#call] pid → Boolean
  # @return [String]
  def self.state(record, exit:, running:, alive: method(:alive?))
    return "running" if running&.include?(record["id"])
    return "delivered" if record["git"] != false && record["delivered"]
    return "ended" if exit
    return "unknown" if running.nil?
    return "starting" if record["pid"].is_a?(Integer) && alive.call(record["pid"]) && same_launcher?(record)

    "ended"
  end

  # Whether the record's launcher is still running: its pid exists and, when
  # the record carries the launcher's start time, the process under that pid
  # started then (a SIGKILLed launcher's pid may since have been reused, and
  # an unrelated process must not hold the session "starting" forever).
  # @param record [Hash]  @return [Boolean]
  def self.launcher_alive?(record)
    record["pid"].is_a?(Integer) && alive?(record["pid"]) && same_launcher?(record)
  end

  # @return [Boolean] false only when the record names the launcher's start
  #   time and the process under its pid started at another time
  def self.same_launcher?(record)
    recorded = record["pid_start"]
    return true unless recorded.is_a?(Integer)

    current = start_time(record["pid"])
    current.nil? || current == recorded
  end

  # The process's start time in clock ticks since boot (/proc/<pid>/stat
  # field 22); nil where /proc can't say.
  # @param pid [Integer]  @return [Integer, nil]
  def self.start_time(pid)
    stat = File.read("/proc/#{pid}/stat")
    Integer(stat[(stat.rindex(")") + 2)..].split[19], exception: false)
  rescue SystemCallError, NoMethodError, TypeError
    nil
  end

  # Whether a process with this pid exists (a launcher's). A reused pid
  # reads as alive; launcher_alive? tells the launcher from a stranger.
  def self.alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::EPERM
    true
  rescue Errno::ESRCH, RangeError
    false
  end

  # A record as `shotgun sessions --json` prints it.
  # @return [Hash] record plus "state" and "exit" (nil until there is one)
  def self.listing_entry(record, dir:, running:, alive: method(:alive?))
    exit = read_exit(dir, record["id"])
    record.merge("state" => state(record, exit: exit, running: running, alive: alive), "exit" => exit)
  end

  # Container ids carrying a session's label (normally one; none once it
  # ended: containers run with --rm).
  # @param id [String]  @param podman [#call] argv → [stdout, success]
  # @return [Array<String>]
  # @raise [Shotgun::Error] when podman can't be asked
  def self.containers(id, podman: method(:podman))
    out, ok = podman.call(["ps", "-q", "--filter", "label=#{Shotgun::Session::LABEL}=#{id}"])
    raise Shotgun::Error, "podman ps failed: #{out.to_s.strip}" unless ok

    out.split
  end

  # Stops or kills a session's containers: stop is podman stop (SIGTERM,
  # then SIGKILL after Runner::STOP_TIMEOUT), kill is SIGKILL now.
  # @param id [String] the session  @param ids [Array<String>] its containers
  # @raise [Shotgun::Error] when podman fails
  def self.signal(id, ids, mode, podman: method(:podman))
    return if ids.empty?

    args = mode == "kill" ? ["kill", "--signal", "KILL", *ids] : ["stop", "--time", Shotgun::Runner::STOP_TIMEOUT.to_s, *ids]
    out, ok = podman.call(args)
    # the container may have ended between ps and here; --rm removed it
    return if ok || containers(id, podman: podman).empty?

    raise Shotgun::Error, "podman #{mode} failed: #{out.to_s.strip}"
  end

  # Runs podman with stdout and stderr captured together.
  # @return [Array(String, Boolean)]
  def self.podman(args)
    out = IO.popen(["podman", *args], err: [:child, :out], &:read)
    [out, $?.success?]
  rescue Errno::ENOENT
    ["podman is not installed", false]
  end

  def self.write_once(path, text)
    tmp = "#{path}.#{Process.pid}.tmp"
    File.write(tmp, text, perm: 0o600)
    File.link(tmp, path)
    true
  rescue Errno::EEXIST
    false
  ensure
    FileUtils.rm_f(tmp) if tmp
  end
  private_class_method :write_once
end
