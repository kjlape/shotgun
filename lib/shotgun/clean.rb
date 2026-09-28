# `shotgun clean`: shows which of a repo's git-mode session volumes exist,
# which are safe to delete, and removes the ones the user confirms.
#
# Pure classification lives here; podman calls and the prompt stay in the CLI
# (exe/shotgun). The universe of deletable volumes is exactly the volumes
# named by this repo's session records — never a pattern match over what
# podman has. Classification mirrors `deliver`: a session is running while
# its labeled container shows up in `podman ps` (Session.running_ids), and
# "delivered" means the record's work has landed (or delivered nothing), so
# the volume holds nothing of value.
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
    section(lines, "undelivered — kept unless you run clean --all:", undelivered, now)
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

  # @param n [Integer]  @param noun [String]  @return [String] "3 minutes"
  def self.plural(n, noun)
    "#{n} #{noun}#{'s' unless n == 1}"
  end
  private_class_method :plural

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
