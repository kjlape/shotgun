require "fileutils"
require_relative "error"

# The agent-state broker (pitches/herdr-state-broker.md): the one way a
# sandboxed agent can say what it is doing, and nothing else.
#
# The sandbox gets a per-session directory (Paths.state_dir, mounted
# read-only at SANDBOX_DIR) holding a FIFO and a tiny sh reporter. A line
# written into the FIFO is "this session's agent is <state>"; the launcher
# on the host reads it, keeps only the three states below, coalesces and
# rate-limits them, and hands each transition to its sinks: a "state" event
# on --events, and herdr for the launching pane (Herdr). The channel has no
# read path and no addressing: the agent can't learn anything through it,
# name another pane or session, or send anything but a state word. herdr's
# control socket never enters the sandbox (it can type into any pane).
#
# The channel is on only when someone listens: a --events stream or a herdr
# pane. Otherwise there is no mount, no FIFO and no reader.
class Shotgun::StateBroker
  # herdr's vocabulary (pane.report_agent): working, blocked (waiting for the
  # user), idle (done, or waiting for the next prompt). herdr derives "done"
  # from idle on an unfocused pane itself.
  STATES = %w[working blocked idle].freeze
  # a line longer than this is dropped whole: the longest state is 7 bytes
  MAX_LINE = 16
  # at most one transition per interval reaches the sinks; a burst in
  # between collapses to its latest state, which is still delivered
  MIN_INTERVAL = 0.2
  # bytes read per wakeup, so a flood can't make one read unbounded
  READ_CHUNK = 4096

  SANDBOX_DIR = "/opt/shotgun/state"
  FIFO = "report"
  HELPER = "shotgun-state"
  # set in the sandbox: the reporter's path, for agents and scripts that
  # want to report themselves (`sh "$SHOTGUN_STATE" working`)
  ENV_VAR = "SHOTGUN_STATE"
  HELPER_PATH = File.join(SANDBOX_DIR, HELPER)

  # The reporter run inside the sandbox. Never fails its caller (an agent
  # hook that exits non-zero can block the agent), never reads stdin (hooks
  # pass JSON there), and gives up after 2 s rather than hang a hook.
  HELPER_SCRIPT = <<~SH
    #!/bin/sh
    # shotgun-state working|blocked|idle — tells shotgun, on the host, what
    # this session's agent is doing. Anything else is ignored.
    case "$1" in working|blocked|idle) ;; *) exit 0 ;; esac
    f=#{File.join(SANDBOX_DIR, FIFO)}
    [ -p "$f" ] || exit 0
    if command -v timeout >/dev/null 2>&1; then
      timeout 2 sh -c 'printf "%s\\n" "$1" > "$2"' shotgun-state "$1" "$f" </dev/null >/dev/null 2>&1
    else
      printf '%s\\n' "$1" > "$f" 2>/dev/null
    fi
    exit 0
  SH

  # Podman flags for the channel: the session's state dir read-only (the
  # agent can open the FIFO for writing — a FIFO isn't refused on a
  # read-only mount — but can't create, replace or remove anything there)
  # and the reporter's path. Empty when the channel is off.
  # @param dir [String, nil] the host dir (Paths.state_dir_path)
  # @return [Array<String>]
  def self.args(dir)
    return [] if dir.nil?

    ["-v", "#{dir}:#{SANDBOX_DIR}:ro,z", "-e", "#{ENV_VAR}=#{HELPER_PATH}"]
  end

  # Splits FIFO bytes into accepted states. Pure apart from its buffer: a
  # partial line waits for the rest; a line over MAX_LINE is dropped up to
  # its newline; anything that isn't exactly a state word is dropped.
  class Lines
    attr_reader :dropped

    def initialize
      @buf = +""
      @skipping = false
      @dropped = 0
    end

    # @param bytes [String]  @return [Array<String>] the states it completed
    def feed(bytes)
      states = []
      bytes.b.each_char do |c|
        if c == "\n"
          if @skipping
            @skipping = false
          else
            STATES.include?(@buf) ? states << @buf.dup : @dropped += 1
          end
          @buf.clear
        elsif @skipping
          next
        elsif @buf.bytesize >= MAX_LINE
          @buf.clear
          @skipping = true
          @dropped += 1
        else
          @buf << c
        end
      end
      states
    end
  end

  # Coalescing rate limit: offer every state, take at most one transition
  # per interval. A state equal to the last one delivered is no transition.
  class Limiter
    def initialize(interval: MIN_INTERVAL)
      @interval = interval
      @last = nil
      @at = nil
      @pending = nil
    end

    def offer(state)
      @pending = state
    end

    # @param now [Float]  @param force [Boolean] ignore the interval (the
    #   final flush)  @return [String, nil] the state to deliver now
    def take(now, force: false)
      return nil if @pending.nil?
      return @pending = nil if @pending == @last
      return nil unless force || @at.nil? || now - @at >= @interval

      @last = @pending
      @at = now
      @pending = nil
      @last
    end

    # @return [Float, nil] seconds until a pending state may go out
    def wait(now)
      return nil if @pending.nil? || @at.nil?

      [@interval - (now - @at), 0].max
    end
  end

  # Prepares the session's channel in dir (already created and vetted by
  # Paths.state_dir): the reporter and the FIFO, then starts the reader.
  # @param dir [String]  @param sinks [Array<#call>] each gets a state
  # @return [StateBroker]
  # @raise [Shotgun::Error] when the files can't be made
  def self.open(dir, sinks)
    File.write(File.join(dir, HELPER), HELPER_SCRIPT, perm: 0o555)
    fifo = File.join(dir, FIFO)
    File.mkfifo(fifo, 0o600)
    new(dir, fifo, sinks)
  rescue SystemCallError => e
    FileUtils.rm_rf(dir)
    raise Shotgun::Error, "agent state: can't prepare #{dir}: #{e.message}"
  end

  attr_reader :dir

  def initialize(dir, fifo, sinks)
    @dir = dir
    @sinks = sinks
    @lines = Lines.new
    @limiter = Limiter.new
    # read end first (non-blocking open needs no writer), then a write end
    # of our own so the reader never sees EOF between the agent's writes
    @reader = File.open(fifo, File::RDONLY | File::NONBLOCK)
    @keep = File.open(fifo, File::WRONLY | File::NONBLOCK)
    @stop = false
    @thread = Thread.new { run }
  end

  # @return [Integer] lines dropped as malformed or oversized so far
  def dropped
    @lines.dropped
  end

  # Stops the reader, delivers what is still pending, and removes the
  # session's dir. Safe to call twice.
  def close
    return if @closed

    @closed = true
    @stop = true
    @thread.join
    @reader.close
    @keep.close
    FileUtils.rm_rf(@dir)
  end

  private

  def run
    until @stop
      now = clock
      timeout = [@limiter.wait(now) || 0.1, 0.1].min
      drain if IO.select([@reader], nil, nil, timeout)
      deliver(@limiter.take(clock))
    end
    # what the agent wrote before it ended (a pipe holds at most 64 KiB)
    16.times { break unless drain }
    deliver(@limiter.take(clock, force: true))
  rescue IOError, SystemCallError
    nil # the session's channel is gone; the session goes on
  end

  # @return [Boolean] whether anything was read
  def drain
    data = @reader.read_nonblock(READ_CHUNK, exception: false)
    return false unless data.is_a?(String)

    @lines.feed(data).each { |state| @limiter.offer(state) }
    true
  end

  def deliver(state)
    return unless state

    @sinks.each do |sink|
      sink.call(state)
    rescue StandardError
      nil # one sink failing (herdr gone) must not silence the others
    end
  end

  def clock
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
