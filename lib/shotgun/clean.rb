# `shotgun clean`: shows which of a repo's git-mode session volumes exist,
# which are safe to delete, and removes the ones the user confirms.
#
# Classification and the confirm/candidate decisions are pure; the only
# podman call here is the removal itself, by exact volume name, one
# `podman volume rm` per name, after an explicit yes on a terminal. The
# universe of deletable volumes is exactly the volumes named by this repo's
# session records — never a pattern match over what podman has.
# Classification mirrors `deliver`: a session is running while its labeled
# container shows up in `podman ps` (Session.running_ids), and "delivered"
# means the record's work has landed (or delivered nothing), so the volume
# holds nothing of value.
class Shotgun::Clean
  # Buckets one repo's session records. running: session ids still on a
  # container (Session.running_ids); exists: volume name → true/false. Order
  # within every bucket is the caller's record order (Session.all: newest
  # started first).
  #   running:     record["id"] in running (never removable)
  #   removable:   not running, delivered, volume exists
  #   undelivered: not running, not delivered, volume exists
  #   gone:        not running, volume missing (kept out of the other buckets
  #                whether delivered or not; a cleaned-up past reads like this)
  # A record can be running with a missing volume (a stale record for a
  # container that never got one); running wins, so it is never offered for
  # deletion.
  # @param records [Array<Hash>]  @param running [Array<String>]
  # @param exists [#call] volume name → Boolean
  # @return [Hash{String => Array<Hash>}] {"running"=>[], "removable"=>[], "undelivered"=>[], "gone"=>[]}
  def self.classify(records, running:, exists:)
    buckets = {"running" => [], "removable" => [], "undelivered" => [], "gone" => []}
    records.each do |record|
      key =
        if running.include?(record["id"])
          "running"
        elsif exists.call(record["volume"])
          record["delivered"] ? "removable" : "undelivered"
        else
          "gone"
        end
      buckets[key] << record
    end
    buckets
  end

  # What this clean run may delete: removable always; undelivered too under
  # --all (the user was warned). Never running, never gone.
  # @param buckets [Hash] from classify  @param all [Boolean] --all
  # @return [Array<Hash>]
  def self.candidates(buckets, all:)
    list = buckets.fetch("removable").dup
    list.concat(buckets.fetch("undelivered")) if all
    list
  end

  # The age of a session, coarse: "just now", "N minute(s) ago",
  # "N hour(s) ago", "N day(s) ago". Days are 24h steps, not calendar days;
  # sessions are short-lived, so the drift doesn't matter.
  # @param record [Hash] with "started" (iso8601)  @param now [Time]
  # @return [String]
  def self.relative_time(record, now: Time.now)
    started = Time.iso8601(record.fetch("started"))
    seconds = (now - started).clamp(0, Float::INFINITY).to_i
    if seconds < 60 then "just now"
    elsif seconds < 3600 then "#{plural(seconds / 60, "minute")} ago"
    elsif seconds < 86_400 then "#{plural(seconds / 3600, "hour")} ago"
    else "#{plural(seconds / 86_400, "day")} ago"
    end
  end

  # The listing: a counts line, then one section per non-empty bucket —
  # removable, undelivered, running, gone last as "already cleaned up: N
  # volume(s)".
  # @param buckets [Hash] from classify  @param now [Time]
  # @return [Array<String>] lines to print
  def self.listing(buckets, now: Time.now)
    running, removable, undelivered, gone = buckets.values_at("running", "removable", "undelivered", "gone")
    lines = ["#{plural(removable.size, "removable volume")} (delivered), " \
             "#{plural(undelivered.size, "undelivered volume")}, " \
             "#{plural(running.size, "session")} still running"]
    section(lines, "removable (delivered, not running):", removable, now)
    section(lines, "undelivered — kept unless you run clean --all (discarding loses any uncommitted work and undelivered commits in them):", undelivered, now)
    section(lines, "running — never removed:", running, now)
    lines << "" << "already cleaned up: #{plural(gone.size, "volume")}" unless gone.empty?
    lines
  end

  # Nothing left to do: no running, removable or undelivered session. Records
  # in the gone bucket are history (already cleaned up or never launched);
  # they get reported once, when clean flips them delivered, and read as
  # nothing on every run after that.
  # @param buckets [Hash] from classify  @return [Boolean]
  def self.nothing?(buckets)
    buckets.values_at("running", "removable", "undelivered").all?(&:empty?)
  end

  # Removes volumes by exact name. A volume podman says is already gone
  # (volume rm exits 125) counts as removed — someone cleaned concurrently,
  # and two racing cleans must not both report failure; any other failure
  # raises, leaving what it can't verify behind. Yields each name whose
  # removal is confirmed, so the caller can report as it goes.
  # @param names [Array<String>] volume names from session records
  # @param runner [#call] podman argv → exit status Integer, or nil when
  #   podman can't run at all (default: system, stdout discarded — podman
  #   echoes each name and the caller reports removals itself — stderr
  #   inherited so podman's own error reaches the user)
  # @param inspect [#call] volume name → [stdout, stderr, status] for the
  #   gone-check behind the 125 path
  # @yield [String] each removed volume name
  # @return [Integer] how many names are now gone
  # @raise [Shotgun::Error] when podman is missing or a removal fails
  def self.remove(names, runner: default_runner, inspect: default_inspect)
    names.count do |name|
      gone =
        case runner.call(["podman", "volume", "rm", name])
        in 0 then true
        in nil then raise Shotgun::Error, "podman is not installed"
        in 125
          _out, err, _status = inspect.call(name)
          raise Shotgun::Error, "podman volume rm #{name} failed" unless err.match?(/no such volume/i)

          true
        else raise Shotgun::Error, "podman volume rm #{name} failed"
        end
      yield name if gone && block_given?
      gone
    end
  end

  # The yes/no question, Approval-style: ask only when input.tty?, question
  # to output (stderr in the CLI, so stdout stays parseable). Nothing is
  # saved — deletion is per-run consent; --yolo never reaches here (the CLI
  # drops it before clean) and must never count as consent.
  # When undelivered sessions are among the volumes, the question says that
  # removing them loses their uncommitted work and undelivered commits.
  # @param count [Integer] volumes at stake
  # @param undelivered [Integer] how many of them are undelivered sessions
  # @param input, output [IO]
  # @return [Boolean]
  def self.confirm(count, undelivered: 0, input: $stdin, output: $stderr)
    return false unless input.tty?

    warning = undelivered.positive? ? " (#{plural(undelivered, "undelivered session")}: uncommitted work and undelivered commits in them will be lost)" : ""
    output.print "Remove #{count} volume#{"s" unless count == 1}#{warning}? [y/N] "
    output.flush
    answer = input.gets.to_s.strip.downcase
    %w[y yes].include?(answer)
  end

  # system is true/false for a command that ran (whatever its exit) and nil
  # only when it couldn't be executed, so only nil means "no podman".
  # @param argv [Array<String>]  @return [Integer, nil] exit status, nil when
  #   podman couldn't be executed at all
  def self.default_runner
    ->(argv) { system(*argv, out: File::NULL).nil? ? nil : $?.exitstatus }
  end
  private_class_method :default_runner

  # @param name [String]  @return [Array(String, String, Process::Status)]
  def self.default_inspect
    lambda do |name|
      out, err, status = Open3.capture3("podman", "volume", "inspect", name)
      [out, err, status]
    end
  end
  private_class_method :default_inspect

  # @param n [Integer]  @param noun [String]  @return [String] "3 minutes"
  def self.plural(n, noun)
    "#{n} #{noun}#{'s' unless n == 1}"
  end

  # Appends a heading + one "    <id>  <age>" line per record.
  # @param lines [Array<String>]  @param heading [String]
  # @param records [Array<Hash>]  @param now [Time]
  # @return [void]
  def self.section(lines, heading, records, now)
    return if records.empty?

    lines << "" << heading
    records.each { |r| lines << "    #{r['id']}  #{relative_time(r, now: now)}" }
  end
  private_class_method :section
end
