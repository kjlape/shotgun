require_relative "error"
require_relative "paths"
require_relative "slug"
require_relative "agent"
require "fileutils"
require "json"
require "securerandom"
require "shellwords"
require "time"

# A git-mode session (.pi-sandbox `git = true`): the agent works in a private
# clone of the read-only host checkout, in a named volume of its own, on the
# branch shotgun/<id>. The host keeps one record per session so a later
# `shotgun deliver` knows where the work is and where it started.
class Shotgun::Session
  DIR = File.join(".config", "shotgun", "sessions") # under $HOME; see Paths::PROTECTED_DIRS
  LABEL = "shotgun.session"
  HELD_KEY = "held_back" # optional, additive: not in KEYS so old records stay readable
  KEYS = %w[id repo volume branch base started delivered].freeze

  # Not an authorship marker (see the pitch's No Gos): only a default so the
  # agent's first commit can't fail with "unable to auto-detect email address"
  # when the host has no identity configured.
  FALLBACK_NAME = "shotgun"
  FALLBACK_EMAIL = "shotgun@localhost.invalid"

  # Unique to the second plus 16 random bits, so parallel launches in the
  # same second still get different branches: "20260927-084215-k3f9".
  # @param time [Time]  @param suffix [String] 4 hex chars (SecureRandom.hex(2))
  # @return [String]
  def self.id(time = Time.now, suffix = SecureRandom.hex(2))
    "#{time.strftime("%Y%m%d-%H%M%S")}-#{suffix}"
  end

  # @param id [String]  @return [String] "shotgun/<id>"
  def self.branch(id)
    "shotgun/#{id}"
  end

  # One volume per session, named after the repo's state volume, so sessions
  # never share a clone: "shotgun-clientrails-a1b2c3-20260927-084215-k3f9".
  # @param repo_dir [String]  @param id [String]
  # @return [String]
  def self.volume(repo_dir, id)
    "#{Shotgun::Slug.state_volume(repo_dir)}-#{id}"
  end

  # Records live on the host under ~/.config/shotgun (a PROTECTED_DIRS entry)
  # so the agent can't edit base or delivered, or point a record at another
  # volume.
  # @param repo_dir [String]  @param home [String]
  # @return [String] ~/.config/shotgun/sessions/<Slug.state_volume(repo_dir)>
  def self.dir(repo_dir, home: Shotgun::Paths.home)
    File.join(home, DIR, Shotgun::Slug.state_volume(repo_dir))
  end

  # @param repo_dir [String]  @param id [String]
  # @param base [String] full SHA of the host HEAD at launch; deliver counts
  #   the agent's commits from here
  # @param started [Time]
  # @return [Hash] {"id", "repo", "volume", "branch", "base", "started" (iso8601), "delivered" => false}
  def self.new_record(repo_dir, id:, base:, started: Time.now)
    abs = File.expand_path(repo_dir)
    {
      "id" => id,
      "repo" => abs,
      "volume" => volume(abs, id),
      "branch" => branch(id),
      "base" => base,
      "started" => started.iso8601,
      "delivered" => false
    }
  end

  # Writes record to <dir>/<id>.json atomically (tmp + rename, 0600; dir
  # 0700), like Approval.save, so a reader never sees half a record.
  # @param dir [String] from Session.dir  @param record [Hash]
  # @return [String] the record's path
  # @raise [Shotgun::Error] when the record can't be written
  def self.write(dir, record)
    FileUtils.mkdir_p(dir, mode: 0o700)
    path = File.join(dir, "#{record.fetch("id")}.json")
    tmp = "#{path}.#{Process.pid}.tmp"
    File.write(tmp, JSON.pretty_generate(record) + "\n", perm: 0o600)
    File.rename(tmp, path)
    path
  rescue SystemCallError => e
    raise Shotgun::Error, "cannot write session record in #{dir}: #{e.message}"
  end

  CLAIM_ATTEMPTS = 8

  # Creates the record exclusively, so two launches that drew the same id
  # (same second, same 16 random bits) can't share a record, a volume or a
  # branch name. On a clash it redraws the random suffix and tries again; the
  # id format is unchanged. The record is written to a tmp file and hard-linked
  # into place: link(2) fails with EEXIST atomically and a reader never sees a
  # half-written record.
  # @param dir [String] from Session.dir  @param record [Hash] from new_record
  # @param suffix [#call] 4 hex chars per call; injectable for tests
  # @param attempts [Integer] total tries before giving up
  # @return [Hash] the record as written: record itself, or a copy under the
  #   redrawn id (id, volume and branch change; callers must use these)
  # @raise [Shotgun::Error] when attempts ids in a row are taken, or the
  #   record can't be written
  def self.claim(dir, record, suffix: -> { SecureRandom.hex(2) }, attempts: CLAIM_ATTEMPTS)
    FileUtils.mkdir_p(dir, mode: 0o700)
    attempts.times do
      path = File.join(dir, "#{record.fetch("id")}.json")
      tmp = "#{path}.#{Process.pid}.tmp"
      begin
        File.write(tmp, JSON.pretty_generate(record) + "\n", perm: 0o600)
        File.link(tmp, path)
        return record
      rescue Errno::EEXIST
        record = reid(record, record["id"].sub(/-[^-]*\z/, "-#{suffix.call}"))
      ensure
        FileUtils.rm_f(tmp)
      end
    end
    raise Shotgun::Error, "could not find an unused session id in #{dir} after #{attempts} tries"
  rescue SystemCallError => e
    raise Shotgun::Error, "cannot write session record in #{dir}: #{e.message}"
  end

  # @param record [Hash]  @param id [String]
  # @return [Hash] record renamed to id, with volume and branch re-derived
  def self.reid(record, id)
    record.merge("id" => id, "volume" => volume(record.fetch("repo"), id), "branch" => branch(id))
  end

  # The launch argv and setup script carry the id planned before approval;
  # after claim redraws it they must name the new one.
  # @param strings [Array<String>]  @param old [String]  @param new [String]
  # @return [Array<String>]
  def self.swap_id(strings, old, new)
    strings.map { |s| s.gsub(old, new) }
  end

  # @param dir [String] from Session.dir
  # @return [Array<Hash>] every parseable record in dir, newest "started" first;
  #   malformed files and records missing a key are skipped; [] when dir is absent
  def self.all(dir)
    records = Dir.glob(File.join(dir, "*.json")).filter_map do |path|
      record = JSON.parse(File.read(path))
      record if record.is_a?(Hash) && KEYS.all? { |k| record.key?(k) }
    rescue JSON::ParserError, SystemCallError
      nil
    end
    records.sort_by { |r| r["started"].to_s }.reverse
  end

  # Sessions ready for delivery: not delivered and not running. Pure; the
  # running ids come from running_ids. Shared by deliver and the launch
  # notice, which is why it lives here.
  # @param records [Array<Hash>]  @param running [Array<String>] session ids
  # @return [Array<Hash>]
  def self.pending(records, running:)
    records.reject { |r| r["delivered"] || running.include?(r["id"]) }
  end

  # How many sessions the launch notice reports as awaiting delivery:
  # ended, undelivered and not marked held back. See pending_counts.
  # @param dir [String] Session.dir(repo)
  # @param running [#call] returns running ids
  # @return [Integer]
  def self.pending_count(dir, running: -> { running_ids })
    pending_counts(dir, running: running).first
  end

  # What the launch notice reports. Unlike deliver, a failed podman query
  # means "say nothing" ([0, 0]), not an error: the notice is a hint and must
  # never block or break a launch. The session being launched isn't counted:
  # its record is written after Plan.for. Launch never inspects workspaces, so
  # "held back" only means the record carries the marker `shotgun deliver`
  # wrote the last time it held that session back (see mark_held).
  # @param dir [String] Session.dir(repo)
  # @param running [#call] returns running ids; called only when some record
  #   is undelivered, so repos without git sessions never shell out to podman
  # @return [Array(Integer, Integer)] [awaiting delivery, held back by
  #   deliver], ended sessions only; [0, 0] when dir is absent or running
  #   raises Shotgun::Error
  def self.pending_counts(dir, running: -> { running_ids })
    undelivered = all(dir).reject { |r| r["delivered"] }
    return [0, 0] if undelivered.empty?

    held, awaiting = pending(undelivered, running: running.call).partition { |r| r[HELD_KEY] }
    [awaiting.size, held.size]
  rescue Shotgun::Error
    [0, 0]
  end

  # The record as `shotgun deliver` leaves it for a session it holds back
  # (dirty or uninspectable): a hint for the launch notice, not a verdict.
  # Deliver re-inspects every pending session on each run regardless.
  # @param record [Hash]  @return [Hash] a copy with the held-back marker set
  def self.mark_held(record)
    record.merge(HELD_KEY => true)
  end

  # Marks a record delivered and drops the held-back marker, which no longer
  # applies.
  # @param record [Hash]  @return [Hash] a copy
  def self.mark_delivered(record)
    record.reject { |k, _| k == HELD_KEY }.merge("delivered" => true)
  end

  # Ids of containers still carrying the session label. A session whose
  # launcher was killed still counts as running while its container lives,
  # and as ended once it's gone (the container runs with --rm), so the
  # launcher never has to write an "ended" mark.
  # @return [Array<String>]
  # @raise [Shotgun::Error] "podman is not installed" (same as Runner), or when
  #   podman ps fails: guessing "nothing running" could deliver half a session
  def self.running_ids
    # .Label, not `index .Labels`: podman 6 renders .Labels as a string, and
    # index on it fails the whole template.
    out = IO.popen(["podman", "ps", "--filter", "label=#{LABEL}",
                    "--format", "{{.Label \"#{LABEL}\"}}"], err: File::NULL, &:read)
    raise Shotgun::Error, "podman ps failed; can't tell which sessions are still running" unless $?.success?

    out.split("\n").map(&:strip).reject(&:empty?).uniq
  rescue Errno::ENOENT
    raise Shotgun::Error, "podman is not installed"
  end

  # Wraps the agent command so the clone exists before the agent starts:
  # clone /host (read-only) into the session volume at /workspace, switch to
  # shotgun/<id> at the launch-time base, and give the clone an identity.
  # --no-hardlinks because /host is read-only and on another filesystem
  # anyway; --no-checkout because switch checks out base right after. The
  # values are Shellwords-escaped into the script; the command goes through
  # "$@" untouched. name/email come from GitDir.identity, read on the host
  # (values only, never a mount); nil falls back to FALLBACK_NAME/EMAIL.
  # @param id [String]  @param base [String] 40-hex SHA
  # @param name [String, nil]  @param email [String, nil]
  # @param command [Array<String>] the agent command; empty → pi (Agent::DEFAULT)
  # @return [Array<String>]
  def self.setup_command(id:, base:, name:, email:, command:)
    command = [Shotgun::Agent::DEFAULT] if command.nil? || command.empty?
    script = <<~SH
      set -e
      git clone --quiet --no-checkout --no-hardlinks /host /workspace
      cd /workspace
      git switch --quiet -c #{Shellwords.escape(branch(id))} #{Shellwords.escape(base)}
      git config user.name #{Shellwords.escape(name || FALLBACK_NAME)}
      git config user.email #{Shellwords.escape(email || FALLBACK_EMAIL)}
      exec "$@"
    SH
    ["sh", "-c", script, "shotgun-setup", *command]
  end
end
