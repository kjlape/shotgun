require_relative "error"
require_relative "paths"
require_relative "override"
require_relative "images"
require_relative "profile"
require_relative "egress"
require_relative "harness"
require "fileutils"
require "json"

class Shotgun::Approval
  GIT_LINE = "git: host repo read-only at /host, agent commits in a private clone at /workspace"
  SIGNING_LINE = "signing: hands the agent signing key to the session (readable inside it); commits signed as the agent identity"

  # What a repo's .pi-sandbox asks for beyond the auto-detected default.
  # .pi-sandbox sits in the writable /workspace, so the agent can edit it;
  # the user approves each exact request once, and the approval lives in the
  # user's config (a PROTECTED_DIRS entry), where the sandbox can't reach it.
  #   repo      real path of the repo (the store key)
  #   profile   the resolved profile, so a detection change (a new Dockerfile)
  #             under an approved request asks again
  #   detected  the auto-detected profile, shown next to a pin
  #   paths     [[entry, host], ...] "~/..." entries and their resolved mounts
  #   git       whether .pi-sandbox grants the git capability (git = true)
  #   signing   whether .pi-sandbox hands the agent signing key to the
  #             session (signing = true); the key itself is not part of the
  #             grant, so rotating it does not ask again
  #   containerfile  the build grant: {path:, digest:, text:} — the path as
  #             written in .pi-sandbox, the SHA-256 of the exact bytes, and
  #             the bytes. nil without a containerfile key. The file lives in
  #             the writable workspace, so building it is a capability grant
  #             at the exact-bytes level: any byte change is a new grant.
  #   approved_containerfile  {digest:, text:} of the store's earlier approval
  #             for this repo when its digest differs — nil on a first grant
  #             or while the bytes still match. Display only: the request
  #             being approved is always `containerfile`, and a yes replaces
  #             the stored record (new digest, new text).
  #   unmask    .pi-sandbox `unmask` patterns: secrets the built-in masks
  #             would cover that the repo asks to expose. The patterns are
  #             the grant (a new file matching an approved pattern is exposed
  #             without asking again); [] when there are none.
  #   exposed   repo-relative files those patterns expose at this launch.
  #             Display only, never part of the record.
  #   egress    hosts .pi-sandbox adds to the allowlist a host-side --egress
  #             set (Egress::Policy#grants): the flag is the host's policy,
  #             and the agent can edit .pi-sandbox, so widening it is a
  #             grant; [] when there are none
  #   agent     the agent .pi-sandbox picks (not pi) when --agent doesn't: it
  #             forwards that agent's credentials, so it is a grant; nil
  #             when there is none
  #   profile_flag  the host's --profile chose `profile` (it only narrows,
  #             Profile.narrowing!), so the profile is not asked for
  #   git_flag  the host's --git turned git mode on, so a .pi-sandbox
  #             git = true is not asked for. `git` still says what
  #             .pi-sandbox asks, so the record is the same with or without
  #             the flag and one approval serves both launches.
  Request = Struct.new(:repo, :profile, :detected, :paths, :git, :containerfile,
                       :approved_containerfile, :unmask, :exposed, :egress, :agent, :signing,
                       :profile_flag, :git_flag, keyword_init: true) do
    # "git" and "containerfile" go in only when granted: approved? compares
    # records exactly, so adding a key to every record would expire approvals
    # saved before it existed and prompt every upgrading user again. The
    # containerfile entry persists the approved text next to its digest so a
    # later changed-run can show the +/- diff — equality is unaffected,
    # because a digest match already implies the same bytes.
    # @return [Hash] exactly what an approval is compared against
    def to_record
      base = {"profile" => profile, "paths" => paths}
      base = base.merge("git" => true) if git
      base = base.merge("signing" => true) if signing
      base = base.merge("unmask" => unmask) if unmask&.any?
      base = base.merge("egress" => egress) if egress&.any?
      base = base.merge("agent" => agent) if agent
      if containerfile
        base = base.merge("containerfile" => {"path" => containerfile[:path],
                                              "digest" => containerfile[:digest],
                                              "text" => containerfile[:text]})
      end
      base
    end

    # @return [Array<String>] the request, one privilege per line
    def lines
      pin =
        if profile_flag then "#{profile} (#{Shotgun::Profile::FLAG}; detected: #{detected})"
        elsif profile == detected then "#{profile} (detected)"
        else "#{profile} (pinned; detected: #{detected})"
        end
      [*containerfile_lines, "profile: #{pin}",
       *paths.map { |entry, host| "mount read/write: #{entry} → #{host}" },
       *([GIT_LINE] if git && !git_flag),
       *([SIGNING_LINE] if signing),
       *unmask_lines,
       *(egress || []).map { |host| "egress allow beyond #{Shotgun::Egress::FLAG}: #{host}" },
       *(["agent: #{agent} (forwards read-only: #{Shotgun::Harness.vetted_labels(agent).join(", ")})"] if agent)]
    end

    private

    # @return [Array<String>] one line per unmask pattern, then what it exposes now
    def unmask_lines
      return [] unless unmask&.any?

      [*unmask.map { |pattern| "expose masked secrets: #{pattern}" },
       "exposed now: #{exposed&.any? ? exposed.join(", ") : "nothing"}"]
    end

    # The build grant's prompt lines, first so the strongest grant leads. Once
    # the approved bytes differ, the +/- diff against the persisted text
    # replaces the instruction list, so a stale approval never silently builds
    # instructions the user never saw.
    # @return [Array<String>]
    def containerfile_lines
      return [] unless containerfile

      if approved_containerfile
        ["build sandbox image from: #{containerfile[:path]} changed since approval:",
         *Shotgun::Images::Diff.changes(approved_containerfile[:text], containerfile[:text])]
      else
        instructions = Shotgun::Images::Containerfile.instructions(containerfile[:text])
        ["build sandbox image from: #{containerfile[:path]} (#{instructions.size} instructions)", *instructions]
      end
    end
  end

  # Detection reads files in the writable /workspace, so the agent can widen
  # the next launch by adding one (a compose.yml, a gtk dependency). The store
  # remembers the profile each repo last launched with; a resolved profile
  # that differs from it is a ProfileChange.
  #   repo      real path of the repo (the store key)
  #   from      the recorded profile (or, for an older entry without one, the
  #             approved request's profile); nil for a repo never launched
  #             (or only with --yolo, which records nothing)
  #   to        the resolved profile this launch would use
  #   triggers  repo-relative files behind the grants `to` gains (Scan's
  #             compose_markers / gui_markers)
  ProfileChange = Struct.new(:repo, :from, :to, :triggers, keyword_init: true) do
    # Only a change that gains a grant (Profile.wider?) asks; a first launch
    # or a narrowing change is recorded silently.
    # @return [Boolean]
    def wider?
      !from.nil? && Shotgun::Profile.wider?(from, to)
    end

    # @param label [String] what the first line calls the change
    # @return [Array<String>] the change, shown in the prompt
    def lines(label = "profile")
      ["#{label}: #{from} → #{to}",
       *("detected from: #{triggers.join(", ")}" if triggers.any?)]
    end
  end

  # The per-repo record key holding the last launched profile. It sits next
  # to the request record but outside it: approved? compares the request
  # record without this key, so recording a profile never expires an approval.
  LAUNCHED = "launched_profile"

  STORE = File.join(".config", "shotgun", "approvals.json") # under $HOME; see Paths::PROTECTED_DIRS

  # Collects what .pi-sandbox asks for beyond detection: a profile pin that
  # differs from the detected profile (unless the host's --profile decided),
  # "~/..." paths (repo-relative paths
  # are already under /workspace and add nothing), the git capability,
  # `unmask` patterns that expose a masked secret, egress hosts that widen a
  # host-side --egress, and
  # the Containerfile build grant. A grant is never silent, so a containerfile
  # key alone already makes a request.
  # @param repo_dir [String]  @param detected [String]  @param profile [String] resolved
  # @param raw [Array<String>] entries as written  @param hosts [Array<String>]
  #   the matching Paths.expand_and_validate result
  # @param git [Boolean] Override#git; a grant is never silent, so it always asks
  # @param containerfile [Hash, nil] {path:, digest:, text:} — Images.snapshot
  #   of the repo's Containerfile; nil without a containerfile key
  # @param unmask [Array<String>] Override#unmask; exposing a secret is a grant
  # @param exposed [Array<String>] Mask::Result#exposed, for the prompt
  # @param egress [Array<String>] Egress::Policy#grants: allowlist hosts
  #   .pi-sandbox adds beyond a host-side --egress
  # @param agent [String, nil] the agent .pi-sandbox picks, when it is not
  #   pi and no --agent flag overrides it
  # @param signing [Boolean] Override#signing; a grant, so it always asks,
  #   even when the host's --git supplied git mode (D29)
  # @param profile_flag [Boolean] `profile` is the host's --profile, which
  #   only narrows: it is never a reason to ask
  # @param git_flag [Boolean] the host's --git is on: a .pi-sandbox
  #   git = true asks for nothing more
  # A supervisor whose flags cover everything .pi-sandbox asks for (git mode
  # and a narrowing profile) gets nil, so a fresh worktree, whose realpath
  # no approval names yet, launches headless.
  # @return [Request, nil] nil when there is nothing beyond the default
  def self.request(repo_dir, detected:, profile:, raw:, hosts:, git: false, containerfile: nil,
                   unmask: [], exposed: [], egress: [], agent: nil, signing: false,
                   profile_flag: false, git_flag: false)
    paths = raw.zip(hosts).select { |entry, _| entry.start_with?("~/") }
    pinned = profile != detected && !profile_flag
    return nil if !pinned && paths.empty? && !(git && !git_flag) && !containerfile && unmask.empty? &&
                  egress.empty? && agent.nil? && !signing

    repo = File.realpath(repo_dir)
    Request.new(repo: repo, profile: profile, detected: detected, paths: paths, git: git,
                containerfile: containerfile, unmask: unmask, exposed: exposed, egress: egress, agent: agent,
                signing: signing, profile_flag: profile_flag, git_flag: git_flag,
                approved_containerfile: containerfile && previous_grant(repo, containerfile[:digest]))
  end

  # Compares the resolved profile with the one the repo last launched with.
  # @param repo_dir [String]  @param profile [String] the resolved profile
  # @param facts [Shotgun::RepoFacts] the scan behind detection; its markers
  #   name the files that triggered each grant `profile` gains
  # @param store [String] approval store path
  # @return [ProfileChange, nil] nil when the recorded profile is unchanged
  # @raise [Shotgun::Error] on a malformed store
  def self.profile_change(repo_dir, profile:, facts:, store: store_path)
    repo = File.realpath(repo_dir)
    stored = load_store(store)[repo]
    # an approval saved before launch profiles were recorded still names the
    # profile the user approved, the best baseline there is
    from = stored.is_a?(Hash) ? stored[LAUNCHED] || stored["profile"] : nil
    from = nil unless Shotgun::PROFILES.include?(from)
    return nil if from == profile

    gained = from ? Shotgun::Profile.gained(from, profile) : []
    triggers = [*(Array(facts.compose_markers) if gained.include?(:nested_engine)),
                *(Array(facts.gui_markers) if gained.include?(:wayland))]
    ProfileChange.new(repo: repo, from: from, to: profile, triggers: triggers)
  end

  # The store's approval for this repo, when it approved different bytes: the
  # digest comparison is what flips the prompt into "changed since approval"
  # with a +/- diff against the persisted text. nil on a first grant, when the
  # store has no record for the repo, or while the digest still matches (then
  # approved? short-circuits the prompt silently anyway).
  # @param repo [String] store key (the repo's real path)
  # @param digest [String] SHA-256 of the requested bytes
  # @return [Hash, nil] {digest:, text:}
  def self.previous_grant(repo, digest)
    stored = load_store(store_path)[repo]
    return nil unless stored.is_a?(Hash) && stored["containerfile"].is_a?(Hash)

    entry = stored["containerfile"]
    return nil if entry["digest"] == digest

    {digest: entry["digest"], text: entry["text"]}
  end
  private_class_method :previous_grant

  # @return [String] the approval store under $HOME
  def self.store_path
    File.join(Shotgun::Paths.home, STORE)
  end

  # Approves request and change before launch: a saved approval for this
  # exact request, --yolo, or a y/N prompt on input (saved on yes). Never
  # prompts without a TTY.
  # headless: never asks, TTY or not, and never defaults to yes. Whatever
  # would have prompted raises ApprovalRequired; only a request already saved
  # in the store (or nothing to approve) proceeds. Silent recordings (a first
  # launch, a narrowing change) behave as usual — they grant nothing. --yolo
  # is unavailable headless: the combination raises instead of approving.
  # An approved request (saved or answered here) covers the profile it
  # resolves to — its record holds that profile, and a profile change under
  # it already asks again — so a widening change is shown inside the request
  # prompt instead of as a second one. With no request, only a widening
  # change asks; an unseen repo or a narrowing change is recorded silently.
  # --yolo approves both without asking and records nothing.
  # @param request [Request, nil]  @param yolo [Boolean] approve without asking or saving
  # @param change [ProfileChange, nil] the resolved profile vs the recorded one
  # @param input [IO] where the answer is read; its tty? decides whether to ask
  # @param output [IO] where the request and prompt are written
  # @param store [String] approval store path
  # @param headless [Boolean] abort instead of asking
  # @param waiting [#call, nil] called with true right before the y/N answer
  #   is read (someone must act: the launcher reports "blocked", StateBroker)
  #   and with false once it is read, or the read failed
  # @raise [Shotgun::ApprovalRequired] headless and approval is needed
  # @raise [Shotgun::Error] if the request or change is declined or cannot be asked about,
  #   or yolo is combined with headless
  def self.check(request, change: nil, yolo: false, headless: false, input: $stdin, output: $stderr, store: store_path,
                 waiting: nil)
    raise Shotgun::Error, "--yolo cannot be combined with --headless" if yolo && headless
    return if yolo

    if request
      unless approved?(request, store)
        output.puts "shotgun: #{File.join(request.repo, Shotgun::Override::FILENAME)} asks for more than the detected default:"
        lines = [*(change.lines("profile since the last launch") if change&.wider?), *request.lines]
        headless_abort(request.repo, "request_not_approved", lines) if headless
        ask(lines, "this request is not approved", "request not approved", input: input, output: output,
                                                                            waiting: waiting)
        save(request, store)
      end
    elsif change&.wider?
      headless_abort(change.repo, "profile_change_not_approved", change.lines) if headless
      output.puts "shotgun: #{change.repo}: the detected profile widened since the last launch:"
      ask(change.lines, "this profile change is not approved", "profile change not approved",
          input: input, output: output, waiting: waiting)
    end
    record_profile(change.repo, change.to, store) if change
  end

  # @raise [Shotgun::ApprovalRequired] always
  def self.headless_abort(repo, reason, lines)
    raise Shotgun::ApprovalRequired.new("not launching: approval required and running headless " \
                                        "(approve it once interactively, then launch again)",
                                        reason: reason, repo: repo, lines: lines)
  end
  private_class_method :headless_abort

  # Shows lines and reads a y/N answer.
  # @raise [Shotgun::Error] without a TTY, or on anything but yes
  def self.ask(lines, unapproved, declined, input:, output:, waiting: nil)
    lines.each { |line| output.puts "  #{line}" }
    unless input.tty?
      raise Shotgun::Error, "not launching: #{unapproved} and there is no terminal to ask on " \
                            "(run shotgun interactively to approve it, or pass --yolo)"
    end

    output.print "approve and remember for this repo? [y/N] "
    output.flush
    waiting&.call(true)
    begin
      answer = input.gets.to_s.strip.downcase
    ensure
      waiting&.call(false)
    end
    raise Shotgun::Error, "not launching: #{declined}" unless %w[y yes].include?(answer)
  end
  private_class_method :ask

  # Exactly this request, or (under --profile) exactly this request at a
  # profile no narrower than the one asked for: the flag only narrows, and
  # what was approved at a wider profile covers the same grants at a
  # narrower one, so a supervisor's --profile repo doesn't void an approval
  # a person gave for the detected compose.
  # @return [Boolean] whether store holds an approval covering this request
  def self.approved?(request, store)
    stored = load_store(store)[request.repo]
    return false unless stored.is_a?(Hash)

    stored = stored.except(LAUNCHED)
    record = request.to_record
    return true if stored == record
    return false unless request.profile_flag && Shotgun::PROFILES.include?(stored["profile"])

    !Shotgun::Profile.wider?(stored["profile"], request.profile) &&
      stored.merge("profile" => request.profile) == record
  end

  # Records request as this repo's approval, replacing any earlier one but
  # keeping the recorded launch profile.
  def self.save(request, store)
    records = load_store(store)
    previous = records[request.repo].is_a?(Hash) ? records[request.repo].slice(LAUNCHED) : {}
    records[request.repo] = request.to_record.merge(previous)
    write_store(records, store)
  end

  # Records profile as the one repo last launched with, keeping its approval.
  # @param repo [String] store key  @param profile [String]  @param store [String]
  def self.record_profile(repo, profile, store)
    records = load_store(store)
    existing = records[repo].is_a?(Hash) ? records[repo] : {}
    records[repo] = existing.merge(LAUNCHED => profile)
    write_store(records, store)
  end

  # Atomic 0600 write (tmp + rename), so a reader never sees half a store.
  def self.write_store(records, store)
    FileUtils.mkdir_p(File.dirname(store), mode: 0o700)
    tmp = "#{store}.#{Process.pid}.tmp"
    File.write(tmp, JSON.pretty_generate(records) + "\n", perm: 0o600)
    File.rename(tmp, store)
  end
  private_class_method :write_store

  # @return [Hash{String => Hash}] repo → approved record; {} when there is no store
  def self.load_store(store)
    return {} unless File.file?(store)

    records = JSON.parse(File.read(store))
    raise Shotgun::Error, "#{store}: expected an object of approvals" unless records.is_a?(Hash)

    records
  rescue JSON::ParserError => e
    raise Shotgun::Error, "#{store}: malformed approvals: #{e.message}"
  end
end
