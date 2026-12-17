require_relative "error"
require "etc"

# Per-launch resource limits on the sandbox container (enhancements/archive/
# resource-limits.md): memory (with no extra swap), CPUs and pids, so a
# runaway spec run, a Chrome leak or a fork bomb is contained in its own
# cgroup instead of starving the host and the other sessions.
#
# On by default, sized from the host: half its memory, three quarters of its
# CPUs, and DEFAULT_PIDS tasks. The host's own flags (--memory, --cpus,
# --pids-limit) set any value, "max" lifting a limit; they need no approval,
# since a limit never changes what the sandbox can see. `.pi-sandbox`
# [limits] (agent-editable) can only lower one: a value above the default is
# capped to it and the summary says so, so an agent can't lift its own next
# launch's limits.
#
# The limits are cgroup v2 limits on the outer container, set in Launch's
# base argv, so every profile carries them, and everything the sandbox
# starts, nested compose containers included, lives in a cgroup below that
# one: the kernel charges it all to the outer limit.
class Shotgun::Limits
  KEYS = %w[memory cpus pids].freeze
  # the host's flags, each the podman flag of the same name
  FLAGS = {"--memory" => "memory", "--cpus" => "cpus", "--pids-limit" => "pids"}.freeze
  # a value only the host's flags may give: no limit at all
  UNLIMITED = "max"
  # the defaults' share of the host
  MEMORY_SHARE = 0.5
  CPU_SHARE = 0.75
  # Podman's own default is 2048; a Rails app's spec run with Chrome, Postgres
  # and a parallel runner can use more threads (pids counts threads), and
  # 4096 still stops a fork bomb.
  DEFAULT_PIDS = 4096
  MIB = 1024 * 1024
  GIB = 1024 * MIB
  # the smallest default memory, whatever the host
  MIN_MEMORY = 512 * MIB
  UNITS = {"b" => 1, "k" => 1024, "m" => MIB, "g" => GIB}.freeze
  MEMORY_RE = /\A(\d+)([bkmg])?\z/i
  # The OOM score the agent's shell-run tools and nested containers get
  # (container/containers.conf has the same value). At the maximum, any of
  # them outranks a process left at the agent's own score, whatever their
  # sizes, so the OOM killer takes them first; among themselves the largest
  # still goes first.
  TOOL_OOM_SCORE_ADJ = 1000
  # bash expands BASH_ENV (command substitution included) when it starts
  # non-interactively, `-c` and `-lc` alike, before running anything, and
  # then sources the result as a file. Here the expansion is the work: the
  # substitution's subshell raises the oom_score_adj of its parent, the
  # starting bash, and expands to nothing, so nothing is sourced. The parent
  # is read from /proc/self/stat, not taken from $$: in a new pid namespace
  # under the sandbox's /proc (an agent's own sandbox, `unshare --pid`), $$
  # names some other process or none. Every built-in agent runs its tool
  # commands through `bash -c` (Codex through dev's shell, bash in the
  # default image), so they and everything they start rank ahead of the
  # agent, which bash never starts. Not inside Codex's own sandbox: its
  # bubblewrap mounts /proc read-only. A command, not a file, so it needs
  # nothing in the image but bash: repo images get it too. Raising one's own
  # score needs no capability, so it works under --cap-drop=all and
  # no-new-privileges; if /proc refuses it, the shell starts anyway and the
  # command runs at the agent's score. sh (dash, ash, or bash as sh) never
  # reads BASH_ENV, so the wrappers and the entrypoint that start the agent
  # leave it at its own score.
  TOOL_OOM_BASH_ENV = "$({ read -r s </proc/self/stat; s=${s##*\\) }; set -- $s; " \
                      "echo #{TOOL_OOM_SCORE_ADJ} >/proc/$2/oom_score_adj; } 2>/dev/null)"

  # memory: bytes, or nil for no limit; cpus: a Float, or nil; pids: an
  # Integer, or nil. sources: key → "default", the flag, or ".pi-sandbox";
  # capped: key → the .pi-sandbox value that was capped to the default
  Set = Struct.new(:memory, :cpus, :pids, :sources, :capped, keyword_init: true)
  # what the defaults are sized from
  Host = Struct.new(:memory, :cpus, keyword_init: true)

  # @return [Host] this machine: MemTotal from /proc/meminfo, the CPUs this
  #   process may run on (Etc.nprocessors honors affinity)
  # @raise [Shotgun::Error] when /proc/meminfo has no MemTotal
  def self.host(meminfo: "/proc/meminfo", cpus: Etc.nprocessors)
    kb = File.foreach(meminfo).lazy.filter_map { |l| l[/\AMemTotal:\s+(\d+)\s+kB/, 1] }.first
    raise Shotgun::Error, "limits: can't read MemTotal from #{meminfo}" unless kb

    Host.new(memory: kb.to_i * 1024, cpus: cpus)
  rescue SystemCallError => e
    raise Shotgun::Error, "limits: can't read #{meminfo}: #{e.message}"
  end

  # Half the host's memory, rounded down to whole GiB (to MiB below 2 GiB),
  # never under MIN_MEMORY; three quarters of its CPUs, at least one; and
  # DEFAULT_PIDS.
  # @param host [Host]  @return [Set] every source "default"
  def self.defaults(host)
    half = (host.memory * MEMORY_SHARE).to_i
    memory = half >= 2 * GIB ? half / GIB * GIB : half / MIB * MIB
    Set.new(memory: [memory, MIN_MEMORY].max, cpus: [(host.cpus * CPU_SHARE).floor, 1].max.to_f,
            pids: DEFAULT_PIDS, sources: KEYS.to_h { |k| [k, "default"] }, capped: {})
  end

  # Checks a .pi-sandbox [limits] table. It may only lower limits, so "max"
  # is refused here (the host's flags lift a limit).
  # @param table [Hash] the parsed TOML table (keys symbols or strings)
  # @return [Hash{String => Numeric}] key → bytes / CPUs / pids
  # @raise [Shotgun::Error] naming the key
  def self.validate!(table)
    raise Shotgun::Error, ".pi-sandbox: [limits] must be a table" unless table.is_a?(Hash)

    table.to_h do |key, value|
      key = key.to_s
      raise Shotgun::Error, ".pi-sandbox: unknown [limits] key #{key.inspect} (expected: #{KEYS.join(", ")})" unless KEYS.include?(key)
      if value.to_s.downcase == UNLIMITED
        raise Shotgun::Error, ".pi-sandbox: [limits] #{key} can't be #{UNLIMITED}: .pi-sandbox only lowers limits " \
                              "(raise one with #{FLAGS.key(key)})"
      end

      [key, parse(key, value, ".pi-sandbox: [limits] #{key}")]
    end
  end

  # Parses one value: memory "512m"/"8g"/bytes, cpus a positive number,
  # pids a positive integer; UNLIMITED ("max") gives nil.
  # @param key [String] one of KEYS  @param value [String, Numeric]
  # @param label [String] what to name in an error
  # @return [Numeric, nil]
  # @raise [Shotgun::Error]
  def self.parse(key, value, label)
    text = value.to_s.strip
    return nil if text.downcase == UNLIMITED

    case key
    when "memory"
      match = text.match(MEMORY_RE)
      bytes = match && match[1].to_i * UNITS.fetch((match[2] || "b").downcase)
      raise Shotgun::Error, "#{label}: expected a size like 512m or 8g (or #{UNLIMITED}), got #{value.inspect}" unless bytes&.positive?
      raise Shotgun::Error, "#{label}: #{text} is below the 6m podman accepts" if bytes < 6 * MIB

      bytes
    when "cpus"
      cpus = Float(text, exception: false)
      raise Shotgun::Error, "#{label}: expected a positive number of CPUs (or #{UNLIMITED}), got #{value.inspect}" unless cpus&.positive? && cpus.finite?

      cpus
    when "pids"
      pids = Integer(text, exception: false)
      raise Shotgun::Error, "#{label}: expected a positive whole number (or #{UNLIMITED}), got #{value.inspect}" unless pids&.positive?

      pids
    end
  end

  # The launch's limits: a host flag wins (any value, "max" lifts the
  # limit), then .pi-sandbox (capped to the default), then the default.
  # CPUs above what the host has are refused (podman would refuse them too).
  # @param config [Hash{String => Numeric}, nil] from validate!
  # @param flags [Hash{String => String}] key → raw flag value
  # @param host [Host]
  # @return [Set]
  # @raise [Shotgun::Error] on a malformed flag value or too many CPUs
  def self.resolve(config: nil, flags: {}, host: self.host)
    defaults = defaults(host)
    sources = {}
    capped = {}
    values = KEYS.to_h do |key|
      default = defaults[key]
      value =
        if flags.key?(key)
          sources[key] = FLAGS.key(key)
          parse(key, flags[key], FLAGS.key(key))
        elsif config&.key?(key)
          if config[key] > default
            capped[key] = config[key]
            sources[key] = "default"
            default
          else
            sources[key] = Shotgun::Override::FILENAME
            config[key]
          end
        else
          sources[key] = "default"
          default
        end
      [key, value]
    end
    if values["cpus"] && values["cpus"] > host.cpus
      raise Shotgun::Error, "#{sources["cpus"]}: #{format_cpus(values["cpus"])} CPUs asked, the host has #{host.cpus}"
    end

    Set.new(memory: values["memory"], cpus: values["cpus"], pids: values["pids"], sources: sources, capped: capped)
  end

  # Podman flags for the limits. Memory goes with an equal --memory-swap: no
  # swap beyond the limit, so a leak hits the limit (and the cgroup's OOM
  # killer) instead of swapping the host to a crawl. A lifted pids limit is
  # -1 (podman's "unlimited"; omitting it would leave podman's default).
  # BASH_ENV (TOOL_OOM_BASH_ENV) puts the agent's tool commands ahead of the
  # agent when the OOM killer picks; it goes with every launch, a lifted
  # memory limit too (the host's own OOM killer picks the same way).
  # @param limits [Set, nil]  @return [Array<String>]
  def self.args(limits)
    return [] unless limits

    [*(["--memory", format_memory(limits.memory), "--memory-swap", format_memory(limits.memory)] if limits.memory),
     *(["--cpus", format_cpus(limits.cpus)] if limits.cpus),
     "--pids-limit", (limits.pids || -1).to_s,
     "-e", "BASH_ENV=#{TOOL_OOM_BASH_ENV}"]
  end

  # @param limits [Set]  @return [String] one summary line
  def self.summary_line(limits)
    parts = [
      "memory #{limits.memory ? "#{format_memory(limits.memory)} (no swap)" : "unlimited"}",
      "cpus #{limits.cpus ? format_cpus(limits.cpus) : "unlimited"}",
      "pids #{limits.pids || "unlimited"}"
    ]
    notes = KEYS.filter_map do |key|
      source = limits.sources[key]
      "#{key} from #{source}" unless source == "default"
    end
    notes += limits.capped.map do |key, asked|
      "#{Shotgun::Override::FILENAME} #{key} #{key == "memory" ? format_memory(asked) : asked} capped to the default " \
        "(raise it with #{FLAGS.key(key)})"
    end
    "limits: #{parts.join(", ")}#{notes.empty? ? " (defaults)" : " (#{notes.join("; ")})"}"
  end

  # For the record and the launch event: nil means no limit.
  # @param limits [Set, nil]  @return [Hash, nil]
  def self.to_h(limits)
    return nil unless limits

    {"memory" => limits.memory && format_memory(limits.memory), "memory_bytes" => limits.memory,
     "cpus" => limits.cpus, "pids" => limits.pids, "sources" => limits.sources,
     "capped" => limits.capped}
  end

  # @param bytes [Integer]  @return [String] "8g", "512m", or bytes
  def self.format_memory(bytes)
    return "#{bytes / GIB}g" if (bytes % GIB).zero?
    return "#{bytes / MIB}m" if (bytes % MIB).zero?
    return "#{bytes / 1024}k" if (bytes % 1024).zero?

    bytes.to_s
  end

  # @param cpus [Float]  @return [String] "4", "1.5"
  def self.format_cpus(cpus)
    cpus == cpus.floor ? cpus.to_i.to_s : cpus.to_s
  end
end
