require_relative "error"
require_relative "paths"
require_relative "override"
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
  Request = Struct.new(:repo, :profile, :detected, :paths, :git, keyword_init: true) do
    # "git" goes in only when granted: approved? compares records exactly, so
    # adding the key to every record would expire approvals saved before it
    # existed and prompt every upgrading user again.
    # @return [Hash] exactly what an approval is compared against
    def to_record
      base = {"profile" => profile, "paths" => paths}
      git ? base.merge("git" => true) : base
    end

    # @return [Array<String>] the request, one privilege per line
    def lines
      pin = profile == detected ? "#{profile} (detected)" : "#{profile} (pinned; detected: #{detected})"
      ["profile: #{pin}", *paths.map { |entry, host| "mount read/write: #{entry} → #{host}" },
       *([GIT_LINE] if git)]
    end
  end

  GIT_LINE = "git: host repo read-only at /host, agent commits in a private clone at /workspace"

  STORE = File.join(".config", "shotgun", "approvals.json") # under $HOME; see Paths::PROTECTED_DIRS

  # Collects what .pi-sandbox asks for beyond detection: a profile pin that
  # differs from the detected profile, "~/..." paths (repo-relative paths
  # are already under /workspace and add nothing), and the git capability.
  # @param repo_dir [String]  @param detected [String]  @param profile [String] resolved
  # @param raw [Array<String>] entries as written  @param hosts [Array<String>]
  #   the matching Paths.expand_and_validate result
  # @param git [Boolean] Override#git; a grant is never silent, so it always asks
  # @return [Request, nil] nil when there is nothing beyond the default
  def self.request(repo_dir, detected:, profile:, raw:, hosts:, git: false)
    paths = raw.zip(hosts).select { |entry, _| entry.start_with?("~/") }
    return nil if profile == detected && paths.empty? && !git

    Request.new(repo: File.realpath(repo_dir), profile: profile, detected: detected, paths: paths, git: git)
  end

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
