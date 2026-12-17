require_relative "error"
require_relative "paths"
require_relative "session"
require_relative "egress"
require_relative "key_transport"
require "fileutils"
require "json"
require "open3"
require "set"
require "time"

# `shotgun clean`: removes what ended sessions leave behind (enhancements/
# archive/session-volume-cleanup.md): git mode's session volumes, once their
# work is delivered (or no agent ever ran in them), the session records with
# their exit/stop files and global id index links, a SIGKILLed launcher's
# egress network and proxy, agent-state dir, session files and signing key
# copy, and,
# across all repos, orphans of those plus redundant per-repo image tags.
#
# Planning is pure: the caller hands in each session's record, exit record
# and Lifecycle.state, and probes (volume exists?, network exists?), and gets
# a Plan of Actions (what would be removed, and why) and kept entries (what
# stays, and why). execute performs a plan. Nothing belonging to a running
# or starting session is ever planned; an undelivered volume (possible work)
# only with --all, which the CLI confirms on a terminal every time.
# Everything removed is named by a session record, or is a leftover of
# shotgun's own naming (egress networks by label and prefix, agent-state dirs
# and session files under Paths::STATE_ROOT and SESSION_FILES_ROOT, `localhost/shotgun-*:repo` tags, the key
# transport's shotgun-signing-<id> copies) — never a
# pattern match over podman's volumes.
class Shotgun::Clean
  # kind: "volume", "egress", "state_dir", "session_files", "signing_secret",
  #   "record", "index", "image_tag"
  #   (and "session" in a kept entry: the whole session is left alone)
  # target: the volume/network/tag name, the key copy's handle
  #   (KeyTransport list), or the path
  # reason: why (an action: "delivered", "never_started", "undelivered",
  #   "ended", "dry_run", "orphan", "dangling", "stale", "duplicate"; a kept
  #   entry: "running", "starting", "unknown", "undelivered", "current",
  #   "only_tag")
  # branches: on an undelivered volume, the session's other branches (names)
  #   or :unreadable; nil when not asked. Never in to_json_h.
  Action = Struct.new(:kind, :target, :session_id, :repo, :reason, :started, :branches, keyword_init: true) do
    # @return [Hash] for --json
    def to_json_h
      {"kind" => kind, "target" => target, "session_id" => session_id, "repo" => repo, "reason" => reason}
    end
  end
  Plan = Struct.new(:actions, :kept, keyword_init: true) do
    def +(other) = Plan.new(actions: actions + other.actions, kept: kept + other.kept)
  end
  # one session as clean sees it: its record, the dir it lives in, its exit
  # record (nil until it has one) and its Lifecycle.state
  Entry = Struct.new(:record, :dir, :exit, :state, keyword_init: true)

  # states whose sessions are left whole: running, starting (the launcher is
  # alive and its container may be about to start), unknown (podman couldn't
  # say)
  HELD = %w[running starting unknown].freeze
  # exit reasons that, with no container id, mean podman never created the
  # container, so nothing ran in the session volume (only in the launcher's
  # own record: one `shotgun stop` wrote for a gone launcher can't know)
  NEVER_STARTED = %w[launch_failed refused stopped killed dry_run approval_required].freeze
  # what `shotgun clean` prunes in image tags: Images.repo_image's tags
  REPO_TAG = %r{\Alocalhost/shotgun-[a-z0-9]*-[0-9a-f]{6}:repo\z}
  # execution order: a session's volume first (its record goes only once the
  # volume is gone), its record after its leftovers
  ORDER = %w[volume egress signing_secret state_dir session_files record index image_tag].freeze
  NOUNS = {"volume" => "volume", "egress" => "egress network", "signing_secret" => "signing key copy",
           "state_dir" => "agent-state dir", "session_files" => "session files dir",
           "record" => "session record", "index" => "index link", "image_tag" => "image tag"}.freeze
  EMPTY = Plan.new(actions: [], kept: []).freeze

  # @param exit [Hash, nil]  @return [Boolean] the session ended before
  #   podman created its container (no container_id), so no agent ran. Never
  #   for a record `shotgun stop` wrote after the launcher was gone
  #   ("launcher_gone"): the container may have run and ended by then.
  def self.never_started?(exit)
    exit.is_a?(Hash) && exit["container_id"].nil? && !exit["launcher_gone"] &&
      NEVER_STARTED.include?(exit["reason"])
  end

  # What clean does with one session.
  #   held state       → kept "session" (nothing touched)
  #   git volume       → removed when delivered or never started, or under
  #                      all (reason "undelivered"); otherwise kept
  #   egress network   → removed when it still exists (a SIGKILLed launcher's)
  #   signing key copy → removed when the key transport still has one
  #   agent-state dir  → removed when it exists (state_dir non-nil)
  #   session files    → likewise (session_files: Paths.session_files_path)
  #   record           → pruned (with its .exit/.stop and index link) once
  #                      nothing of the session is kept: a workspace session,
  #                      a dry run, a git session whose volume is gone or
  #                      removed here
  # @param entry [Entry]  @param all [Boolean] --all
  # @param workspace [#call] record → its git-mode workspace (a volume
  #   name) or nil: the session's backend's workspace_handle, so clean
  #   reaches the workspace only through the backend (D11)
  # @param volume_exists [#call] volume name → Boolean
  # @param network_exists [#call] network name → Boolean
  # @param state_dir [String, nil] the session's agent-state dir when it exists
  # @param session_files [String, nil] its session files dir when it exists
  # @param secret_exists [#call] session id → the key copy's handle, or nil
  # @param branches [#call, nil] record → Array of other branch names, or
  #   :unreadable; asked only for an undelivered volume (kept, or removed by
  #   --all), never for a delivered, running or never-started one
  # @return [Plan]
  def self.session_plan(entry, all:, workspace:, volume_exists:, network_exists:, state_dir: nil, session_files: nil,
                        secret_exists: ->(_id) { nil }, branches: nil)
    record = entry.record
    id = record["id"]
    act = lambda do |kind, target, reason|
      Action.new(kind: kind, target: target, session_id: id, repo: record["repo"], reason: reason,
                 started: record["started"])
    end
    return Plan.new(actions: [], kept: [act.call("session", id, entry.state)]) if HELD.include?(entry.state)

    actions = []
    kept = []
    volume = workspace.call(record)
    if volume && volume_exists.call(volume)
      reason =
        if record["delivered"] then "delivered"
        elsif never_started?(entry.exit) then "never_started"
        elsif all then "undelivered"
        end
      action = act.call("volume", volume, reason || "undelivered")
      action.branches = branches.call(record) if branches && (reason.nil? || reason == "undelivered")
      (reason ? actions : kept) << action
    end
    network = record["egress"].is_a?(Hash) ? record["egress"]["network"] : nil
    actions << act.call("egress", network, "ended") if network.is_a?(String) && network_exists.call(network)
    secret = secret_exists.call(id)
    actions << act.call("signing_secret", secret, "ended") if secret
    actions << act.call("state_dir", state_dir, "ended") if state_dir
    actions << act.call("session_files", session_files, "ended") if session_files
    if kept.empty?
      reason = entry.exit.is_a?(Hash) && entry.exit["reason"] == "dry_run" ? "dry_run" : "ended"
      actions << act.call("record", File.join(entry.dir, "#{id}.json"), reason)
    end
    Plan.new(actions: actions, kept: kept)
  end

  # @param entries [Array<Entry>]  @param state_dir [#call] id → existing
  #   agent-state dir or nil
  # @param session_files [#call] id → existing session files dir or nil
  # @param secret_exists [#call] id → the key copy's handle, or nil
  # @param workspace [#call] see session_plan
  # @return [Plan] every session's plan, in entries' order
  def self.plan(entries, all:, workspace:, volume_exists:, network_exists:, state_dir: ->(_id) { nil },
                session_files: ->(_id) { nil }, secret_exists: ->(_id) { nil }, branches: nil)
    entries.map do |entry|
      session_plan(entry, all: all, workspace: workspace, volume_exists: volume_exists,
                          network_exists: network_exists, state_dir: state_dir.call(entry.record["id"]),
                          session_files: session_files.call(entry.record["id"]), secret_exists: secret_exists,
                          branches: branches)
    end.reduce(EMPTY, :+)
  end

  # Agent-state (or session files) dirs no session record names (left by a launcher that was
  # killed, or whose record was removed by hand). Only entries named like a
  # session id; a symlink is listed (and later removed), never followed.
  # @param root [String] <home>/Paths::STATE_ROOT or SESSION_FILES_ROOT
  # @param known [Set<String>] every session id with a record
  # @param kind [String] "state_dir" or "session_files"
  # @return [Array<Action>]
  def self.orphan_state_dirs(root, known, kind: "state_dir")
    return [] unless File.directory?(root) && !File.symlink?(root)

    Dir.children(root).sort.filter_map do |name|
      path = File.join(root, name)
      next unless name.match?(Shotgun::Paths::STATE_ID) && !known.include?(name)
      next unless File.symlink?(path) || File.directory?(path)

      Action.new(kind: kind, target: path, session_id: name, reason: "orphan")
    end
  end

  # Signing key copies no session record names (left by a launcher that was
  # killed, or whose record was removed by hand).
  # @param handles [Hash{String => String}] KeyTransport list: id → handle
  # @param known [Set<String>] every session id with a record
  # @return [Array<Action>]
  def self.orphan_secrets(handles, known)
    handles.sort.filter_map do |id, handle|
      Action.new(kind: "signing_secret", target: handle, session_id: id, reason: "orphan") unless known.include?(id)
    end
  end

  # Index links whose record is gone (deleted by hand, or by an older clean).
  # @param index_dir [String] Session.root/Session::INDEX
  # @return [Array<Action>]
  def self.dangling_index(index_dir)
    return [] unless File.directory?(index_dir)

    Dir.children(index_dir).sort.filter_map do |name|
      path = File.join(index_dir, name)
      next unless File.symlink?(path) && !File.exist?(path)

      Action.new(kind: "index", target: path, session_id: name, reason: "dangling")
    end
  end

  # Redundant per-repo image tags (Images.repo_image: one tag per repo
  # path, so test runs and scratch repos leave many tags on one image).
  #   current: a known repo that still builds from a containerfile → kept
  #   stale:   a known repo that is gone or no longer has one → untagged
  #   unknown: untagged when another tag (any) still names the same image,
  #            else the first one (sorted) is kept and the rest untagged
  # Untagging never deletes an image; one left with no tag is podman's to
  # prune (`podman image prune`).
  # @param images [Array<Array(String, String)>] [tag, image id], every tag
  #   podman has (tags of other names only count as "another tag")
  # @param known [Hash{String => Symbol}] tag → :current or :stale
  # @return [Plan]
  def self.image_plan(images, known:)
    actions = []
    kept = []
    act = ->(tag, reason) { Action.new(kind: "image_tag", target: tag, reason: reason) }
    images.group_by(&:last).sort_by(&:first).each do |_id, tags|
      tags = tags.map(&:first).uniq.sort
      ours, others = tags.partition { |t| t.match?(REPO_TAG) }
      current = ours.select { |t| known[t] == :current }
      unknown = ours.reject { |t| known.key?(t) }
      current.each { |tag| kept << act.call(tag, "current") }
      ours.select { |t| known[t] == :stale }.each { |tag| actions << act.call(tag, "stale") }
      next if unknown.empty?

      if others.empty? && current.empty?
        kept << act.call(unknown.first, "only_tag")
        unknown = unknown.drop(1)
      end
      unknown.each { |tag| actions << act.call(tag, "duplicate") }
    end
    Plan.new(actions: actions, kept: kept)
  end

  # Which repos' image tags are still wanted: every repo shotgun knows (from
  # session records and the approval store), under the path as recorded and
  # its real path. A repo whose .pi-sandbox can't be read keeps its tag.
  # @param repos [Array<String>]  @param load [#call] repo → Override
  # @return [Hash{String => Symbol}] tag → :current or :stale (current wins)
  def self.known_tags(repos, load: ->(repo) { Shotgun::Override.load(repo) })
    known = {}
    repos.uniq.each do |repo|
      status =
        if !File.directory?(repo) then :stale
        else
          begin
            load.call(repo).containerfile ? :current : :stale
          rescue Shotgun::Error
            :current
          end
        end
      [repo, (File.realpath(repo) rescue nil)].compact.uniq.each do |path|
        tag = Shotgun::Images.repo_image(path)
        known[tag] = status unless known[tag] == :current
      end
    end
    known
  end

  # Performs the actions in ORDER, one at a time; a failure is reported and
  # the rest go on, except that a session whose volume could not be removed
  # keeps its record.
  # @param actions [Array<Action>]
  # @yield [Action, String, nil] each action and its error message (nil: done)
  # @return [Integer] how many failed
  def self.execute(actions, podman: method(:podman), runner: default_runner, inspect: default_inspect)
    failed = 0
    kept_records = Set.new
    actions.sort_by.with_index { |a, i| [ORDER.index(a.kind), i] }.each do |action|
      error =
        if action.kind == "record" && kept_records.include?(action.session_id)
          "kept: the session's volume was not removed"
        else
          begin
            perform(action, podman: podman, runner: runner, inspect: inspect)
            nil
          rescue Shotgun::Error, SystemCallError => e
            e.message
          end
        end
      kept_records << action.session_id if error && action.kind == "volume"
      failed += 1 if error
      yield action, error if block_given?
    end
    failed
  end

  # @raise [Shotgun::Error, SystemCallError]
  def self.perform(action, podman:, runner:, inspect:)
    case action.kind
    when "volume" then remove([action.target], runner: runner, inspect: inspect)
    when "egress"
      Shotgun::Egress.stop(Shotgun::Egress::Proxy.new(network: action.target, container: action.target),
                           podman: podman)
    # execute is the Podman backend's (Backend::Podman.execute_cleanup), so
    # a key copy goes through podman's transport (D2)
    when "signing_secret" then Shotgun::Backend::Podman.key_transport.remove(action.target, podman: podman)
    when "state_dir", "session_files" then remove_state_dir(action.target)
    when "record" then remove_record(action.target)
    when "index" then FileUtils.rm_f(action.target) if File.symlink?(action.target)
    when "image_tag"
      # the name twice: `podman untag <image>` alone strips every name the
      # image has, other tags (the default image's own) included
      out, ok = podman.call(["untag", action.target, action.target])
      raise Shotgun::Error, "podman untag #{action.target} failed: #{out.to_s.strip}" unless ok
    else raise Shotgun::Error, "internal: unknown clean action #{action.kind}"
    end
  end
  private_class_method :perform

  # Removes one agent-state or session files dir, only if it sits directly in
  # STATE_ROOT or SESSION_FILES_ROOT under a session-id name (a symlink there is removed, never followed).
  # @param path [String]  @raise [Shotgun::Error] for any other path
  def self.remove_state_dir(path)
    roots = [Shotgun::Paths::STATE_ROOT, Shotgun::Paths::SESSION_FILES_ROOT].map { |r| File.join(Shotgun::Paths.home, r) }
    unless roots.include?(File.dirname(path)) && File.basename(path).match?(Shotgun::Paths::STATE_ID)
      raise Shotgun::Error, "refusing to remove #{path}: not an agent-state or session files dir"
    end

    FileUtils.rm_rf(path)
  end

  # Removes a session record with its .exit and .stop files, and its index
  # link when the link points at this record (or nowhere).
  # @param path [String] <sessions>/<repo slug>/<id>.json
  # @raise [Shotgun::Error] for a path outside a session store
  def self.remove_record(path)
    dir = File.dirname(path)
    id = File.basename(path, ".json")
    root = File.dirname(dir)
    unless path.end_with?(".json") && id.match?(Shotgun::Session::ID_RE) &&
           File.basename(root) == File.basename(Shotgun::Session::DIR) && File.basename(dir) != Shotgun::Session::INDEX
      raise Shotgun::Error, "refusing to remove #{path}: not a session record"
    end

    index = File.join(root, Shotgun::Session::INDEX, id)
    ours = File.symlink?(index) && (File.readlink(index) == File.join("..", File.basename(dir), "#{id}.json") ||
                                    !File.exist?(index))
    %w[json exit stop].each { |ext| FileUtils.rm_f(File.join(dir, "#{id}.#{ext}")) }
    FileUtils.rm_f(index) if ours
  end

  # "2 volumes, 1 session record" for the counted actions.
  # @param actions [Array<Action>]  @return [String]
  def self.describe(actions)
    ORDER.filter_map do |kind|
      n = actions.count { |a| a.kind == kind }
      plural(n, NOUNS.fetch(kind)) if n.positive?
    end.join(", ")
  end

  # The age of a session, coarse: "just now", "N minute(s) ago",
  # "N hour(s) ago", "N day(s) ago". Days are 24h steps, not calendar days;
  # sessions are short-lived, so the drift doesn't matter.
  # @param record [Hash] with "started" (iso8601)  @param now [Time]
  # @return [String] ("?" when started is missing or malformed)
  def self.relative_time(record, now: Time.now)
    started = Time.iso8601(record.fetch("started").to_s)
    seconds = (now - started).clamp(0, Float::INFINITY).to_i
    if seconds < 60 then "just now"
    elsif seconds < 3600 then "#{plural(seconds / 60, "minute")} ago"
    elsif seconds < 86_400 then "#{plural(seconds / 3600, "hour")} ago"
    else "#{plural(seconds / 86_400, "day")} ago"
    end
  rescue ArgumentError, KeyError
    "?"
  end

  # The listing: a counts line for session volumes, one section per
  # non-empty group of sessions (removable, undelivered, running), then a
  # line or section per other kind of action.
  # @param plan [Plan]  @param now [Time]
  # @return [Array<String>] lines to print
  def self.listing(plan, now: Time.now)
    volumes = plan.actions.select { |a| a.kind == "volume" }
    removable = volumes.reject { |a| a.reason == "undelivered" }
    forced = volumes.select { |a| a.reason == "undelivered" }
    undelivered = plan.kept.select { |k| k.kind == "volume" }
    held = plan.kept.select { |k| k.kind == "session" }
    lines = ["#{plural(removable.size, "removable volume")} (delivered), " \
             "#{plural(undelivered.size + forced.size, "undelivered volume")}, " \
             "#{plural(held.size, "session")} still running"]
    section(lines, "removable (delivered, not running):", removable, now) { |a| ("never started" if a.reason == "never_started") }
    section(lines, "undelivered — kept unless you run clean --all (discarding may lose uncommitted work and undelivered commits):", undelivered, now) { |a| branches_note(a) }
    section(lines, "undelivered — removed by --all (may lose uncommitted work and undelivered commits):", forced, now) { |a| branches_note(a) }
    section(lines, "running — never removed:", held, now) { |a| (a.reason unless a.reason == "running") }
    records = plan.actions.select { |a| a.kind == "record" }
    unless records.empty?
      dry = records.count { |a| a.reason == "dry_run" }
      lines << "" << "session records to prune: #{records.size}#{" (#{dry} from dry runs)" if dry.positive?}"
    end
    {"state_dir" => "agent-state dirs to remove", "session_files" => "session files to remove",
     "egress" => "egress leftovers to remove",
     "signing_secret" => "signing key copies to remove",
     "index" => "dangling index links to remove"}.each do |kind, heading|
      found = plan.actions.select { |a| a.kind == kind }
      next if found.empty?

      names = found.map { |a| kind == "egress" ? a.target : a.session_id }
      lines << "" << "#{heading}: #{names.join(", ")}"
    end
    tags = plan.actions.select { |a| a.kind == "image_tag" }
    unless tags.empty?
      lines << "" << "image tags to untag (an image stays while another tag names it):"
      tags.each { |a| lines << "    #{a.target}  #{a.reason}" }
    end
    lines
  end

  # The branches a clone holds besides the one HEAD is on, that aren't just
  # the session's base: pure selection from its branch list (no objects).
  # @param refs [Hash] SessionRefs.list's result  @param base [String, nil]
  #   the session's base commit
  # @return [Array<String>] branch names, sorted
  def self.other_branches(refs, base)
    head = refs[:head]
    refs[:branches].reject { |name, sha| "refs/heads/#{name}" == head || sha == base }.keys.sort
  end

  # @param action [Action]
  # @return [String, nil] the "other branches" row note, nil when not asked
  #   or when there are none
  def self.branches_note(action)
    case action.branches
    when :unreadable then "other branches: could not be read"
    when Array then "other branches: #{action.branches.map { |n| n.gsub(/[[:cntrl:]]/, "?") }.join(", ")}" unless action.branches.empty?
    end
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
  # removing them may lose uncommitted work and undelivered commits.
  # @param what [String] describe's text ("2 volumes, 1 session record")
  # @param undelivered [Integer] how many undelivered session volumes
  # @param input, output [IO]
  # @return [Boolean]
  def self.confirm(what, undelivered: 0, input: $stdin, output: $stderr)
    return false unless input.tty?

    warning = undelivered.positive? ? " (#{plural(undelivered, "undelivered session")}: may lose uncommitted work and undelivered commits)" : ""
    output.print "Remove #{what}#{warning}? [y/N] "
    output.flush
    answer = input.gets.to_s.strip.downcase
    %w[y yes].include?(answer)
  end

  # system is true/false for a command that ran (whatever its exit) and nil
  # only when it couldn't be executed, so only nil means "no podman".
  # @return [#call] argv → Integer exit status, nil when podman couldn't run
  def self.default_runner
    ->(argv) { system(*argv, out: File::NULL).nil? ? nil : $?.exitstatus }
  end
  private_class_method :default_runner

  # @return [#call] name → [stdout, stderr, Process::Status]
  def self.default_inspect
    lambda do |name|
      out, err, status = Open3.capture3("podman", "volume", "inspect", name)
      [out, err, status]
    end
  end
  private_class_method :default_inspect

  # Runs podman with stdout and stderr captured apart; stderr joins the
  # output only on failure, for the message.
  # @param args [Array<String>]  @return [Array(String, Boolean)]
  def self.podman(args)
    out, err, status = Open3.capture3("podman", *args)
    [status.success? ? out : "#{out}#{err}", status.success?]
  rescue Errno::ENOENT
    ["podman is not installed", false]
  end

  # @param n [Integer]  @param noun [String]  @return [String] "3 minutes"
  def self.plural(n, noun)
    "#{n} #{noun}#{'s' unless n == 1}"
  end

  # Appends a heading + one "    <id>  <age>[  <note>]" line per entry.
  # @yield [Action] the note for an entry, or nil
  def self.section(lines, heading, entries, now)
    return if entries.empty?

    lines << "" << heading
    entries.each do |a|
      note = block_given? ? yield(a) : nil
      lines << "    #{a.session_id}  #{relative_time({"started" => a.started}, now: now)}#{"  #{note}" if note}"
    end
  end
  private_class_method :section
end
