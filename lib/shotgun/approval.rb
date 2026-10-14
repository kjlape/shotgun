require_relative "error"
require_relative "paths"
require_relative "override"
require_relative "images"
require "fileutils"
require "json"

class Shotgun::Approval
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
  Request = Struct.new(:repo, :profile, :detected, :paths, :git, :containerfile,
                       :approved_containerfile, keyword_init: true) do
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
      if containerfile
        base = base.merge("containerfile" => {"path" => containerfile[:path],
                                              "digest" => containerfile[:digest],
                                              "text" => containerfile[:text]})
      end
      base
    end

    # @return [Array<String>] the request, one privilege per line
    def lines
      pin = profile == detected ? "#{profile} (detected)" : "#{profile} (pinned; detected: #{detected})"
      [*containerfile_lines, "profile: #{pin}",
       *paths.map { |entry, host| "mount read/write: #{entry} → #{host}" },
       *([GIT_LINE] if git)]
    end

    private

    # The build grant's prompt lines, first so the strongest grant leads: on a
    # first approval the header plus every instruction line (exactly what the
    # build would run); once the approved bytes differ, the +/- diff against
    # the persisted text instead — a stale approval never silently builds
    # instructions the user never saw.
    # @return [Array<String>]
    def containerfile_lines
      return [] unless containerfile

      if approved_containerfile
        ["build sandbox image from: #{containerfile[:path]} changed since approval:",
         *Shotgun::Images.changes(approved_containerfile[:text], containerfile[:text])]
      else
        ["build sandbox image from: #{containerfile[:path]} (#{Shotgun::Images.instructions(containerfile[:text]).size} instructions)",
         *Shotgun::Images.instructions(containerfile[:text])]
      end
    end
  end

  GIT_LINE = "git: host repo read-only at /host, agent commits in a private clone at /workspace"

  STORE = File.join(".config", "shotgun", "approvals.json") # under $HOME; see Paths::PROTECTED_DIRS

  # Collects what .pi-sandbox asks for beyond detection: a profile pin that
  # differs from the detected profile, "~/..." paths (repo-relative paths
  # are already under /workspace and add nothing), the git capability, and
  # the Containerfile build grant. A grant is never silent, so a containerfile
  # key alone already makes a request.
  # @param repo_dir [String]  @param detected [String]  @param profile [String] resolved
  # @param raw [Array<String>] entries as written  @param hosts [Array<String>]
  #   the matching Paths.expand_and_validate result
  # @param git [Boolean] Override#git; a grant is never silent, so it always asks
  # @param containerfile [Hash, nil] {path:, digest:, text:} — Images.snapshot
  #   of the repo's Containerfile; nil without a containerfile key
  # @return [Request, nil] nil when there is nothing beyond the default
  def self.request(repo_dir, detected:, profile:, raw:, hosts:, git: false, containerfile: nil)
    paths = raw.zip(hosts).select { |entry, _| entry.start_with?("~/") }
    return nil if profile == detected && paths.empty? && !git && !containerfile

    repo = File.realpath(repo_dir)
    Request.new(repo: repo, profile: profile, detected: detected, paths: paths, git: git,
                containerfile: containerfile,
                approved_containerfile: containerfile && previous_grant(repo, containerfile[:digest]))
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

  # Approves request before launch: a saved approval for this exact request,
  # --yolo, or a y/N prompt on input (saved on yes). Never prompts without a TTY.
  # @param request [Request, nil]  @param yolo [Boolean] approve without asking or saving
  # @param input [IO] where the answer is read; its tty? decides whether to ask
  # @param output [IO] where the request and prompt are written
  # @param store [String] approval store path
  # @raise [Shotgun::Error] if the request is declined or cannot be asked about
  def self.check(request, yolo: false, input: $stdin, output: $stderr, store: store_path)
    return if request.nil? || yolo || approved?(request, store)

    output.puts "shotgun: #{File.join(request.repo, Shotgun::Override::FILENAME)} asks for more than the detected default:"
    request.lines.each { |line| output.puts "  #{line}" }
    unless input.tty?
      raise Shotgun::Error, "not launching: this request is not approved and there is no terminal to ask on " \
                            "(run shotgun interactively to approve it, or pass --yolo)"
    end

    output.print "approve and remember for this repo? [y/N] "
    output.flush
    answer = input.gets.to_s.strip.downcase
    raise Shotgun::Error, "not launching: request not approved" unless %w[y yes].include?(answer)

    save(request, store)
  end

  # @return [Boolean] whether store holds an approval of exactly this request
  def self.approved?(request, store)
    load_store(store)[request.repo] == request.to_record
  end

  # Records request as this repo's approval, replacing any earlier one.
  def self.save(request, store)
    records = load_store(store)
    records[request.repo] = request.to_record
    FileUtils.mkdir_p(File.dirname(store), mode: 0o700)
    tmp = "#{store}.#{Process.pid}.tmp"
    File.write(tmp, JSON.pretty_generate(records) + "\n", perm: 0o600)
    File.rename(tmp, store)
  end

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
