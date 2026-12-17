require "fileutils"
require "json"
require "socket"
require "io/wait"
require_relative "error"

# The agent-state broker (pitches/archive/herdr-state-broker.md): the one way a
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

  # The command an agent hook runs to report a state.
  # @param state [String]  @return [String]
  def self.hook_command(state)
    "sh #{HELPER_PATH} #{state}"
  end

  # Claude Code's state hooks, passed with `--settings` (Agent): a prompt
  # or tool use means working, a permission or question dialog means
  # blocked, a finished (or failed) turn and a fresh session mean idle.
  # Merged with the user's settings, never replacing their hooks.
  # @return [Hash]
  def self.claude_settings
    hook = ->(state, matcher = nil) { [{**({"matcher" => matcher} if matcher), "hooks" => [{"type" => "command", "command" => hook_command(state), "timeout" => 5}]}] }
    {"hooks" => {
      "SessionStart" => hook.call("idle"),
      "UserPromptSubmit" => hook.call("working"),
      "PreToolUse" => hook.call("working"),
      "PostToolUse" => hook.call("working"),
      "PermissionRequest" => hook.call("blocked"),
      "Notification" => hook.call("blocked", "permission_prompt|elicitation_dialog"),
      "Stop" => hook.call("idle"),
      "StopFailure" => hook.call("idle")
    }}
  end

  # Codex's state hooks, copied into its session-only home as hooks.json by
  # its setup (Agent) when the channel is on. Same mapping as Claude Code's.
  # Codex runs a hook only once it is trusted, so CODEX_TRUST rides along.
  # @return [Hash]
  def self.codex_hooks
    hook = ->(state) { [{"hooks" => [{"type" => "command", "command" => hook_command(state), "timeout" => 5}]}] }
    {"hooks" => {
      "SessionStart" => hook.call("idle"),
      "UserPromptSubmit" => hook.call("working"),
      "PreToolUse" => hook.call("working"),
      "PostToolUse" => hook.call("working"),
      "PermissionRequest" => hook.call("blocked"),
      "Stop" => hook.call("idle")
    }}
  end

  # Where Codex's setup puts codex_hooks (its session-only CODEX_HOME).
  CODEX_HOOKS_PATH = "/home/dev/.codex/hooks.json"
  # Codex's trust records for exactly codex_hooks at CODEX_HOOKS_PATH, as
  # Codex 0.174.0 (the default image's pin) writes them when "Trust all" is
  # picked in its hook review: config.toml `hooks.state."<file>:<event>:0:0"`
  # tables with a hash of the hook. How Codex derives the hash isn't
  # documented, so these are recorded, not computed: changing codex_hooks
  # or Codex's version means recording them again (bin/record-codex-hook-trust;
  # the integration test fails when they no longer match). Without a match
  # Codex simply doesn't run the hooks (exec) or asks to review them (TUI).
  CODEX_TRUST = {
    "session_start" => "sha256:3eb339ff946ff49e2f27d29360cad7df803e63728719aaeb1540ed07d75698e4",
    "user_prompt_submit" => "sha256:9d6e084151b3626244e0d2d867062c75b42afffdf40096345352368ac5bd05c8",
    "pre_tool_use" => "sha256:98fd0cbc6a2542eb5fb18a26b01db3ed92e80515ea8da49100db8b6792289d99",
    "post_tool_use" => "sha256:f0e41281e9291b906cbcf1b41ed1e91000613f43b249dca6ecdd53101d75ec97",
    "permission_request" => "sha256:bdb556f914f9d65025305324db568460d7f1cc8ebbb6bfd84560c1abb5208775",
    "stop" => "sha256:181f2ec92ace72bd85cb5a8ba0d2a4d2c33a2040153cda093ca486a70dc0c708"
  }.freeze

  # @return [String] CODEX_TRUST as config.toml tables, appended to the
  #   session's copy of Codex's config
  def self.codex_trust_toml
    CODEX_TRUST.map do |event, hash|
      "\n[hooks.state.\"#{CODEX_HOOKS_PATH}:#{event}:0:0\"]\ntrusted_hash = \"#{hash}\"\n"
    end.join
  end

  # pi's state extension, loaded with `-e` (Agent) when the channel is on:
  # a new session is idle, a run is working until pi has settled, and while
  # any extension holds the in-process "herdr:blocked" event active (the
  # convention herdr's own pi extension listens to) it is blocked. It opens
  # the FIFO non-blocking and gives up on any error, so pi never waits on it.
  PI_EXTENSION = <<~TS
    // shotgun: reports pi's state through this session's agent-state channel
    // (written by shotgun for each session; edits are lost).
    import fs from "node:fs";

    const FIFO = "#{File.join(SANDBOX_DIR, FIFO)}";

    function send(state: string): void {
      try {
        const fd = fs.openSync(FIFO, fs.constants.O_WRONLY | fs.constants.O_NONBLOCK);
        try {
          fs.writeSync(fd, state + "\\n");
        } finally {
          fs.closeSync(fd);
        }
      } catch {
        // no reader, a full pipe, no channel: the session goes on
      }
    }

    export default function (pi: any) {
      let active = false;
      let blocked = 0;
      let last: string | undefined;
      const publish = () => {
        const state = blocked > 0 ? "blocked" : active ? "working" : "idle";
        if (state === last) return;
        last = state;
        send(state);
      };

      pi.events.on("herdr:blocked", (data: any) => {
        blocked = data?.active ? blocked + 1 : Math.max(0, blocked - 1);
        publish();
      });
      pi.on("session_start", (_event: any, ctx: any) => {
        active = ctx?.isIdle?.() === false;
        publish();
      });
      pi.on("agent_start", () => {
        active = true;
        publish();
      });
      pi.on("agent_settled", (_event: any, ctx: any) => {
        if (ctx?.isIdle?.() !== true) return;
        active = false;
        publish();
      });
    }
  TS

  # The agents' hook files written into the state dir, by file name.
  # @return [Hash{String => String}]
  def self.agent_files
    {"claude-settings.json" => JSON.pretty_generate(claude_settings) + "\n",
     "codex-hooks.json" => JSON.pretty_generate(codex_hooks) + "\n",
     "codex-trust.toml" => codex_trust_toml,
     "pi-state.ts" => PI_EXTENSION}
  end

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
    agent_files.each { |name, text| File.write(File.join(dir, name), text, perm: 0o444) }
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

  # Stops the reader, delivers what is still pending, closes the sinks
  # that can be closed (herdr's release), and removes the session's dir.
  # Safe to call twice.
  def close
    return if @closed

    @closed = true
    @stop = true
    @thread.join
    @reader.close
    @keep.close
    FileUtils.rm_rf(@dir)
    @sinks.each do |sink|
      sink.close if sink.respond_to?(:close)
    rescue StandardError
      nil
    end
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

  # herdr, seen from the host only. A launcher started in a herdr pane
  # inherits HERDR_ENV=1, HERDR_SOCKET_PATH and HERDR_PANE_ID (the same
  # guard herdr's own integrations use); none of them, nor the socket, is
  # ever passed to the sandbox. The launcher speaks two methods of herdr's
  # socket API for its own pane: pane.report_agent (a state) and
  # pane.release_agent (the session ended: screen detection takes over).
  module Herdr
    SOURCE = "shotgun"
    TIMEOUT = 0.5

    # socket: herdr's control socket  pane: the launching pane's id
    Target = Struct.new(:socket, :pane)

    # @param env [Hash]  @return [Target, nil] nil outside herdr
    def self.detect(env = ENV)
      return nil unless env["HERDR_ENV"] == "1"

      socket = env["HERDR_SOCKET_PATH"].to_s
      pane = env["HERDR_PANE_ID"].to_s
      return nil if socket.empty? || pane.empty?

      Target.new(socket, pane)
    end

    # @return [Hash] a pane.report_agent request for the launching pane
    def self.report_request(target, state, agent:, seq:)
      request("pane.report_agent", {"pane_id" => target.pane, "source" => SOURCE, "agent" => agent,
                                    "state" => state, "seq" => seq})
    end

    # @return [Hash] a pane.release_agent request for the launching pane
    def self.release_request(target, agent:, seq:)
      request("pane.release_agent", {"pane_id" => target.pane, "source" => SOURCE, "agent" => agent, "seq" => seq})
    end

    def self.request(method, params)
      {"id" => "#{SOURCE}:#{Process.pid}:#{params["seq"]}", "method" => method, "params" => params}
    end
    private_class_method :request

    # Sends one request and waits briefly for its response line. Best
    # effort: herdr being gone, slow or refusing never fails the session.
    # @return [Hash, nil] the response, nil on any failure
    def self.call(target, request, timeout: TIMEOUT)
      sock = Socket.new(:UNIX, :STREAM)
      begin
        if sock.connect_nonblock(Socket.sockaddr_un(target.socket), exception: false) == :wait_writable
          return nil unless sock.wait_writable(timeout)

          begin
            sock.connect_nonblock(Socket.sockaddr_un(target.socket))
          rescue Errno::EISCONN
            nil
          end
        end
        sock.write(JSON.generate(request) + "\n")
        line = +""
        until line.include?("\n") || line.bytesize > 65_536
          return nil unless sock.wait_readable(timeout)

          chunk = sock.read_nonblock(4096, exception: false)
          break if chunk.nil?
          next if chunk == :wait_readable

          line << chunk
        end
        JSON.parse(line.lines.first.to_s)
      ensure
        sock.close
      end
    rescue SystemCallError, IOError, JSON::ParserError, ArgumentError
      nil
    end

    # A StateBroker sink that reports each state for the launching pane and
    # releases the pane when the broker closes.
    class Reporter
      def initialize(target, agent:)
        @target = target
        @agent = agent
        @seq = 0
      end

      def call(state)
        Herdr.call(@target, Herdr.report_request(@target, state, agent: @agent, seq: next_seq))
      end

      def close
        Herdr.call(@target, Herdr.release_request(@target, agent: @agent, seq: next_seq))
      end

      private

      # herdr orders reports by seq; microseconds keep a later launcher in
      # the same pane ahead of an earlier one
      def next_seq
        @seq = [@seq + 1, (Time.now.to_f * 1_000_000).to_i].max
      end
    end
  end

  def clock
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
