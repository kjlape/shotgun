require_relative "error"
require_relative "paths"
require_relative "slug"
require_relative "agent"
require_relative "git_dir"
require "fileutils"
require "json"
require "securerandom"
require "shellwords"
require "time"

# Every launch is a session with an id and a host-side record (so a
# supervisor can list, stop or kill it; see Lifecycle). In git mode
# (.pi-sandbox `git = true`) the session is also where the work is: the agent
# works in a private clone of the read-only host checkout, in a named volume
# of its own, on the branch shotgun/<id>, and the record tells a later
# `shotgun deliver` where the work is and where it started. Outside git mode
# the record ("git" => false) carries only the lifecycle fields; deliver,
# clean and the launch notice never see it (Session.all).
class Shotgun::Session
  DIR = File.join(".config", "shotgun", "sessions") # under $HOME; see Paths::PROTECTED_DIRS
  # <DIR>/ids/<id>: a symlink to the record, claimed first, so an id is unique
  # across repos (stop/kill take a bare id) and is found without a scan.
  # Repo dirs are Slug.state_volume names ("shotgun-…"), so it can't clash.
  INDEX = "ids"
  LABEL = "shotgun.session"
  HELD_KEY = "held_back" # optional, additive: not in KEYS so old records stay readable
  KEYS = %w[id repo volume branch base started delivered].freeze
  # A caller's --session-id: it becomes part of a volume name, a branch name
  # (shotgun/<id>), a podman label and a file name, so only characters all of
  # them take, no dots (no "..", ".lock" or hidden files), at most 64.
  ID_RE = /\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/

  # Refused when the id a caller asked for is already in use; the CLI exits 2
  # (a refusal), not 3 (a launch failure).
  class Taken < Shotgun::Error; end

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

  # @param id [String] a caller's --session-id
  # @return [String] id
  # @raise [Shotgun::Error] when it can't name a volume, branch and label
  def self.validate_id!(id)
    return id if id.is_a?(String) && id.match?(ID_RE)

    raise Shotgun::Error, "invalid session id #{id.to_s.inspect}: use 1-64 letters, digits, '-' or '_', " \
                          "starting with a letter or digit"
  end

  # Whether a session with this id exists anywhere (any repo), ended ones
  # included: a reused id would share a branch name, a volume name or a
  # stop/kill target with the earlier session. A read only; claim is the
  # atomic check.
  # @param id [String] valid  @param home [String]  @return [Boolean]
  def self.taken?(id, home: Shotgun::Paths.home)
    !find(id, home: home).nil? || File.symlink?(File.join(root(home), INDEX, id))
  end

  # Whether the repo still has a shotgun/<id> branch, e.g. one delivered by
  # an earlier session whose record and id link `shotgun clean` has since
  # pruned (taken? no longer sees it). A git-mode session under that id
  # could never deliver: deliver never moves an existing branch. Like
  # GitDir.head, `git rev-parse` runs no hooks or fsmonitor.
  # @param repo_dir [String]  @param id [String] valid
  # @return [Boolean]
  def self.branch_taken?(repo_dir, id)
    IO.popen(Shotgun::GitDir::CLEAN_ENV, ["git", "-C", repo_dir, "rev-parse", "--verify", "--quiet",
                                          "refs/heads/#{branch(id)}"], err: File::NULL, &:read)
    $?.success?
  rescue Errno::ENOENT
    false
  end

  # @param home [String]  @return [String] ~/.config/shotgun/sessions
  def self.root(home = Shotgun::Paths.home)
    File.join(home, DIR)
  end

  # Finds a session's record by id alone, through the index (sessions from
  # before it had none, so every repo dir is searched next).
  # @param id [String] valid (validate_id!: no path characters)
  # @return [Array(String, Hash), nil] [the record's dir, the record]
  def self.find(id, home: Shotgun::Paths.home)
    index = File.join(root(home), INDEX, id)
    paths = [*([index] if File.exist?(index)), *Dir.glob(File.join(root(home), "*", "#{id}.json"))]
    paths.each do |path|
      record = read(path)
      return [File.dirname(File.realpath(path)), record] if record && record["id"] == id
    end
    nil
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
  # @return [Hash] {"id", "repo", "git" => true, "volume", "branch", "base",
  #   "started" (iso8601), "delivered" => false}
  def self.new_record(repo_dir, id:, base:, started: Time.now)
    abs = File.expand_path(repo_dir)
    {
      "id" => id,
      "repo" => abs,
      "git" => true,
      "volume" => volume(abs, id),
      "branch" => branch(id),
      "base" => base,
      "started" => started.iso8601,
      "delivered" => false
    }
  end

  # A launch outside git mode: nothing to deliver, so no volume, branch or
  # base; the lifecycle fields (Lifecycle.launch_fields) are added at launch.
  # @param repo_dir [String]  @param id [String]  @param started [Time]
  # @return [Hash] {"id", "repo", "git" => false, "started"}
  def self.workspace_record(repo_dir, id:, started: Time.now)
    {"id" => id, "repo" => File.expand_path(repo_dir), "git" => false, "started" => started.iso8601}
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
  # branch name. The id is claimed first in the index next to the repo dirs
  # (a symlink to the record: symlink(2) fails with EEXIST atomically), so it
  # is unique across repos too. On a clash a generated id redraws its random
  # suffix and tries again (the id format is unchanged); a caller's id
  # (redraw: false) is refused instead. The record is written to a tmp file
  # and hard-linked into place: link(2) fails with EEXIST atomically and a
  # reader never sees a half-written record.
  # @param dir [String] from Session.dir  @param record [Hash] from new_record
  #   or workspace_record
  # @param suffix [#call] 4 hex chars per call; injectable for tests
  # @param attempts [Integer] total tries before giving up
  # @param redraw [Boolean] false for a caller-supplied id
  # @return [Hash] the record as written: record itself, or a copy under the
  #   redrawn id (id, volume and branch change; callers must use these)
  # @raise [Taken] when redraw is false and the id is in use
  # @raise [Shotgun::Error] when attempts ids in a row are taken, or the
  #   record can't be written
  def self.claim(dir, record, suffix: -> { SecureRandom.hex(2) }, attempts: CLAIM_ATTEMPTS, redraw: true)
    FileUtils.mkdir_p(dir, mode: 0o700)
    index_dir = File.join(File.dirname(dir), INDEX)
    FileUtils.mkdir_p(index_dir, mode: 0o700)
    attempts.times do
      id = record.fetch("id")
      return record if claim_once(dir, index_dir, record)
      raise Taken, "session id #{id} is already in use" unless redraw

      record = reid(record, id.sub(/-[^-]*\z/, "-#{suffix.call}"))
    end
    raise Shotgun::Error, "could not find an unused session id in #{dir} after #{attempts} tries"
  rescue SystemCallError => e
    raise Shotgun::Error, "cannot write session record in #{dir}: #{e.message}"
  end

  # @return [Boolean] true when record is now on disk under its id; false on
  #   a clash in the index or the repo dir (nothing of ours is left behind)
  def self.claim_once(dir, index_dir, record)
    id = record.fetch("id")
    index = File.join(index_dir, id)
    begin
      File.symlink(File.join("..", File.basename(dir), "#{id}.json"), index)
    rescue Errno::EEXIST
      return false
    end
    path = File.join(dir, "#{id}.json")
    tmp = "#{path}.#{Process.pid}.tmp"
    begin
      File.write(tmp, JSON.pretty_generate(record) + "\n", perm: 0o600)
      File.link(tmp, path)
      true
    rescue Errno::EEXIST
      # a record from before the index: the id stays taken through it
      FileUtils.rm_f(index)
      false
    rescue StandardError
      # no record was written: don't leave the id claimed by a dangling link
      FileUtils.rm_f(index)
      raise
    ensure
      FileUtils.rm_f(tmp)
    end
  end
  private_class_method :claim_once

  # @param record [Hash]  @param id [String]
  # @return [Hash] record renamed to id, with volume and branch re-derived
  #   (git mode only: a workspace record has neither) and the lifecycle
  #   "mounts" list following it: the session volume (<state volume>-<id>)
  #   the agent-state dir (<STATE_ROOT>/<id>) and the session files
  #   (<SESSION_FILES_ROOT>/<id>/…), the sources named after the id
  def self.reid(record, id)
    old = record.fetch("id")
    renamed = record.merge("id" => id)
    if record["mounts"].is_a?(Array)
      renamed["mounts"] = record["mounts"].map do |m|
        m.merge("source" => m["source"].to_s.sub(%r{(?<=[-/])#{Regexp.escape(old)}(?=/|\z)}, id))
      end
    end
    return renamed if record["git"] == false

    renamed.merge("volume" => volume(record.fetch("repo"), id), "branch" => branch(id))
  end

  # The launch argv and setup script carry the id planned before approval;
  # after claim redraws it they must name the new one.
  # @param strings [Array<String>]  @param old [String]  @param new [String]
  # @return [Array<String>]
  def self.swap_id(strings, old, new)
    strings.map { |s| s.gsub(old, new) }
  end

  # Git-mode records only: what deliver, clean and the launch notice work on.
  # @param dir [String] from Session.dir
  # @return [Array<Hash>] every parseable git-mode record in dir, newest
  #   "started" first; malformed files, records missing a key and workspace
  #   records ("git" => false) are skipped; [] when dir is absent
  def self.all(dir)
    records(dir).select { |r| r["git"] != false && KEYS.all? { |k| r.key?(k) } }
  end

  # Every session record in dir, git mode or not (the `shotgun sessions`
  # listing).
  # @param dir [String] from Session.dir
  # @return [Array<Hash>] newest "started" first; [] when dir is absent
  def self.records(dir)
    found = Dir.glob(File.join(dir, "*.json")).filter_map { |path| read(path) }
    found.sort_by { |r| r["started"].to_s }.reverse
  end

  # Every session record of every repo.
  # @param home [String]  @return [Array<Hash>] newest "started" first
  def self.records_everywhere(home: Shotgun::Paths.home)
    dirs = Dir.glob(File.join(root(home), "*")).select { |d| File.directory?(d) && File.basename(d) != INDEX }
    dirs.flat_map { |d| records(d) }.sort_by { |r| r["started"].to_s }.reverse
  end

  # @param path [String]
  # @return [Hash, nil] the record, or nil when it is missing, malformed or
  #   lacks an id, repo or start time
  def self.read(path)
    record = JSON.parse(File.read(path))
    record if record.is_a?(Hash) && %w[id repo started].all? { |k| record[k].is_a?(String) }
  rescue JSON::ParserError, SystemCallError
    nil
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

  SIGNING_CHECK = <<~SH.freeze
    if ! command -v ssh-keygen >/dev/null 2>&1; then
      echo "shotgun: signing = true needs ssh-keygen in the image; rebuild the default image from container/ or install openssh-keygen in yours (docs/profiles.md, The image contract)" >&2
      exit 127
    fi
  SH

  # @param signing [Hash, nil]  @return [String] git config lines, "" when nil
  def self.signing_config(signing)
    return "" unless signing

    <<~SH
      git config gpg.format ssh
      git config user.signingkey #{Shellwords.escape(signing.fetch(:key_path))}
      git config commit.gpgsign true
      git config tag.gpgsign true
    SH
  end

  # Wraps the agent command so the clone exists before the agent starts:
  # clone /host (read-only) into the session volume at /workspace, switch to
  # shotgun/<id> at the launch-time base, and give the clone an identity.
  # --no-hardlinks because /host is read-only and on another filesystem
  # anyway; --no-checkout because switch checks out base right after. The
  # values are Shellwords-escaped into the script; the command goes through
  # "$@" untouched. name/email come from GitDir.identity, read on the host
  # (values only, never a mount); nil falls back to FALLBACK_NAME/EMAIL.
  # With signing, name/email are the agent identity from the key (D11), not
  # the host's, and key_path is the transport's in-container path; the clone
  # then SSH-signs commits and tags by default, and the script stops with 127
  # before cloning when the image has no ssh-keygen (D12).
  # @param id [String]  @param base [String] 40-hex SHA
  # @param name [String, nil]  @param email [String, nil]
  # @param command [Array<String>] the agent command; empty → pi (Agent::DEFAULT)
  # @param signing [Hash, nil] {key_path: String} or nil for no signing
  # @return [Array<String>]
  def self.setup_command(id:, base:, name:, email:, command:, signing: nil)
    command = [Shotgun::Agent::DEFAULT] if command.nil? || command.empty?
    check = signing ? SIGNING_CHECK : ""
    script = <<~SH
      set -e
      #{check}git clone --quiet --no-checkout --no-hardlinks /host /workspace
      cd /workspace
      git switch --quiet -c #{Shellwords.escape(branch(id))} #{Shellwords.escape(base)}
      git config user.name #{Shellwords.escape(name || FALLBACK_NAME)}
      git config user.email #{Shellwords.escape(email || FALLBACK_EMAIL)}
      #{signing_config(signing)}exec "$@"
    SH
    ["sh", "-c", script, "shotgun-setup", *command]
  end
end
