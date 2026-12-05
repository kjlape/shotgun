require_relative "error"
require "securerandom"

class Shotgun::Runner
  # Seconds `podman stop` gives the container before SIGKILL.
  STOP_TIMEOUT = 5
  # Signals that mean "the terminal or its owner is gone". The container's
  # PID 1 ignores a SIGHUP it has no handler for, and podman run dying takes
  # nothing with it, so without this the container outlives shotgun.
  TEARDOWN_SIGNALS = %w[HUP TERM].freeze

  # Runs podman with our stdio inherited. podman -t owns the terminal: it sets
  # raw mode, forwards window size and SIGWINCH, and exits with the container.
  # With -i, piped stdin (and its EOF) reaches the container.
  # The container gets a name of our own so that when shotgun gets SIGHUP or
  # SIGTERM (terminal closed, pane killed, ssh dropped) or podman run dies
  # from a signal, we can `podman stop` it instead of leaving an orphan that
  # keeps the repo mounted. SIGKILL of shotgun itself cannot be caught.
  # podman gets no descriptor beyond stdio (close_others), so a supervisor's
  # --events descriptor never reaches it.
  # @param argv [Array<String>] a `podman run ...` argv
  # @param name [String, nil] the container name (the session record names
  #   it before launch); nil: a fresh one
  # @param cidfile [String, nil] where podman writes the container id
  # @param info [Hash] filled with :interrupted (the HUP/TERM teardown ran)
  # @return [Integer] container exit code
  # @raise [Shotgun::Error] if podman is not installed or fails to start
  def self.run(argv, name: nil, cidfile: nil, info: {})
    if ENV["SHOTGUN_NO_LAUNCH"] # test hook: print summary + argv, don't launch
      require "shellwords"
      warn "shotgun: would run: #{Shellwords.join(argv)}"
      return 0
    end

    unless system("podman", "--version", out: File::NULL, err: File::NULL)
      raise Shotgun::Error, "podman is not installed"
    end

    name, argv = name_container(argv, name || container_name)
    argv = argv.dup.insert(argv.index("run") + 1, "--cidfile", cidfile) if cidfile
    torn_down = false
    pid = Process.spawn(*argv, close_others: true)
    # Ctrl-C reaches podman directly (same process group; it proxies the
    # signal to the container) — don't die before it does
    previous = {"INT" => trap("INT", "IGNORE")}
    TEARDOWN_SIGNALS.each do |sig|
      previous[sig] = trap(sig) do
        torn_down = true
        stop_container(name)
      end
    end
    begin
      _, status = Process.waitpid2(pid)
    ensure
      previous.each { |sig, handler| trap(sig, handler) }
      info[:interrupted] = torn_down
      # also covers podman run killed on its own: the container is still up
      stop_container(name) if torn_down || status.nil? || status.signaled?
    end
    status.exitstatus || 128 + status.termsig.to_i
  rescue Errno::ENOENT
    raise Shotgun::Error, "podman is not installed"
  end

  # "shotgun-<8 hex>". Random, not derived from the repo or session id, so
  # parallel sessions never collide, nor does a caller's session id with the
  # egress proxy's "shotgun-egress-…" names. The session id is the label.
  # @return [String]
  def self.container_name
    "shotgun-#{SecureRandom.hex(4)}"
  end

  # Inserts `--name <name>` after `run`.
  # @param argv [Array<String>] starting ["podman", "run", ...]
  # @param name [String]
  # @return [Array(String, Array<String>)] the name and the new argv
  def self.name_container(argv, name = container_name)
    i = argv.index("run") or return [name, argv]
    [name, argv.dup.insert(i + 1, "--name", name)]
  end

  # Best-effort `podman stop` (the container runs with --rm, so stopping also
  # removes it). Errors are ignored: the container is usually already gone.
  # @param name [String]
  def self.stop_container(name)
    system("podman", "stop", "--ignore", "--time", STOP_TIMEOUT.to_s, name,
           in: File::NULL, out: File::NULL, err: File::NULL)
  end
end
