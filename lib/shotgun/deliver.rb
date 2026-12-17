require_relative "error"
require_relative "session"
require_relative "workspace_status"
require "open3"
require "shellwords"
require "tempfile"
require "tmpdir"

# `shotgun deliver`: lands each ended git-mode session's commits in the host
# repo as a new shotgun/<id> branch.
#
# The session volume is agent-written, so host git touches it in exactly two
# ways, both after check_clone has ruled out every way its git dir could
# redirect host git to some other repo on the host: WorkspaceStatus reads it
# through a disposable trusted git dir to hold back a session with
# uncommitted work, and `git fetch <clone>/.git` copies its HEAD into a temporary ref.
# Every later step (counting, subject, signature check, branch creation) reads
# only objects already in the host repo.
#
# Rootless podman keeps volumes under volumes/<name>/, a 0700 dir owned by a
# subordinate uid, so the host user can't even stat the clone. Only the
# reading side runs inside `podman unshare` (the check and upload-pack, via
# --upload-pack); the fetching git runs as the plain host user, so the objects
# and refs it writes into the host repo keep the user's ownership.
class Shotgun::Deliver
  TMP = "refs/shotgun-deliver" # temporary refs, removed before exit
  UNSHARE = ["podman", "unshare"].freeze

  # clone: the volume's mountpoint; sha: the fetched clone HEAD;
  # commits: base..sha count; subject: tip subject (control chars replaced)
  # signatures: {agent:, unsigned:, other:} for a session that ran with
  # signing, [:unchecked, reason] when the host couldn't verify, nil otherwise
  Item = Struct.new(:record, :clone, :tmp_ref, :sha, :commits, :subject, :signatures, keyword_init: true) do
    def branch = Shotgun::Session.branch(record["id"])
  end

  # One reason a session is held back from delivery. kind: :dirty (the workspace has
  # uncommitted work; detail is nil) or :inspection_error (it couldn't be
  # checked reliably; detail says why). An inspection error is never a
  # finding of uncommitted work, and never a clean result either.
  Problem = Struct.new(:record, :kind, :detail, :mountpoint, keyword_init: true)

  # Raised when some sessions couldn't be delivered while others may have
  # been: each failure is one already-sanitized, single-line string naming
  # its session or branch (git stderr and ids are agent-influenced), for the
  # caller to print as one "shotgun: " line apiece.
  class Failed < Shotgun::Error
    # @return [Array<String>] nonempty, one line per failure, in order
    attr_reader :failures

    # @param failures [Array<String>]
    def initialize(failures)
      @failures = failures
      super(failures.join("; "))
    end
  end

  # Checks the git dir of an agent-written clone. The agent could make it
  # redirect a reader elsewhere on the host (a .git file or symlink,
  # commondir, objects/info/alternates, or a symlinked objects/, refs/ or
  # packed-refs), and then a fetch would copy some other host repo into this
  # one, where the next session could read it at /host. Git never creates
  # symlinks inside .git, so any symlink there is refused.
  # @param clone [String] the clone's work tree (the volume's mountpoint)
  # @param wrap [Array<String>] command prefix that can read the clone
  #   (UNSHARE for a real volume; [] for a plain directory)
  # @return [void]
  # @raise [Shotgun::Error] when <clone>/.git is missing, a symlink, or a file,
  #   when .git/commondir or .git/objects/info/alternates exists, or when
  #   anything under .git is a symlink
  def self.check_clone(clone, wrap: [])
    gitdir = File.join(clone, ".git")
    out, err, status = Open3.capture3(*wrap, "sh", "-c", CHECK, "shotgun-check", gitdir)
    raise Shotgun::Error, "cannot inspect #{gitdir}: #{err.strip}" unless status.success?

    reason = out.lines.first&.strip
    raise Shotgun::Error, "#{gitdir} #{reason}; refusing to fetch from it" if reason && !reason.empty?
  end

  # Prints the first redirect found, or nothing. `find` doesn't follow
  # symlinks, and $1 itself is tested with -L before anything follows it.
  CHECK = <<~'SH'
    g=$1
    if [ -L "$g" ]; then echo "is a symlink"; exit 0; fi
    if [ ! -e "$g" ]; then echo "is missing"; exit 0; fi
    if [ ! -d "$g" ]; then echo "is not a directory"; exit 0; fi
    for f in commondir objects/info/alternates; do
      if [ -e "$g/$f" ] || [ -L "$g/$f" ]; then echo "has a $f redirect"; exit 0; fi
    done
    link=$(find "$g" -type l -print | head -n 1)
    if [ -n "$link" ]; then echo "contains a symlink (${link#"$g"/})"; fi
  SH

  # @param volume [String] session volume name
  # @return [String, nil] its host mountpoint, nil when the volume is gone
  # @raise [Shotgun::Error] when podman is missing or inspect fails otherwise
  def self.mountpoint(volume)
    out, err, status = Open3.capture3("podman", "volume", "inspect", "--format", "{{.Mountpoint}}", volume)
    return out.strip if status.success?
    return nil if err.match?(/no such volume/i)

    raise Shotgun::Error, "podman volume inspect #{volume} failed: #{err.strip}"
  rescue Errno::ENOENT
    raise Shotgun::Error, "podman is not installed"
  end

  # Phase 1, touches no branch. First a preflight over every record: find
  # the volume, check_clone, and ask WorkspaceStatus (a trusted temp git dir
  # that never runs the clone's config or hooks) whether the workspace has
  # uncommitted work. A session that is dirty or can't be checked is held
  # back whole: it is never fetched, never returned as empty, and the caller
  # never marks it delivered, so its record and storage stay as they were
  # and it is reported again on every run. The others go on. Then, per clean
  # record in order: gone volume → empty, fetch the clone's HEAD into a temp
  # ref, count base..HEAD (0 → empty), read the tip subject, and refuse if
  # shotgun/<id> already exists somewhere else. HEAD is what counts,
  # whatever branch the agent left checked out.
  # A session whose fetch, count or branch check fails (or hits any other
  # StandardError, reported as "<Class>: <message>") is isolated: its temp
  # ref is removed and one "session <id>: <why>" line is appended to `failures` and the rest still prepare, so one
  # bad session never strands the others.
  # Preflight is per session too: a dirty or uninspectable session (an Errno
  # from Open3 included, which becomes an inspection problem rather than a
  # crash) is held back whole and collected in `held`; it is never fetched or
  # marked delivered, and the clean ones still go on. Delivering them cannot
  # hide the held work, because the held session keeps its record and storage.
  # Without `held` the first such session raises, so it is never dropped
  # silently. Any exception escaping the loop removes every temp ref made so far.
  # @param repo_dir [String] host repo
  # @param records [Array<Hash>] pending session records
  # @param mountpoint [#call] volume name → path or nil (default: podman)
  # @param wrap [Array<String>] command prefix that can read a volume
  # @param failures [Array<String>] collects per-session failure lines
  #   (the failed sessions stay pending)
  # @param held [Array<Problem>, nil] collects one Problem per dirty or
  #   uninspectable session, in record order (those stay pending); nil makes
  #   the first one raise, since a held-back session must never be dropped
  #   silently
  # @return [Array(Array<Item>, Array<Hash>)] [deliverable items, empty records]
  # @raise [Shotgun::Error] naming the first held-back session, only when held
  #   is nil
  def self.prepare(repo_dir, records, mountpoint: method(:mountpoint), wrap: UNSHARE, failures:, held: nil)
    items = []
    empty = []
    made = []
    done = false
    sources, problems = preflight(records, mountpoint: mountpoint, wrap: wrap)
    if held
      held.concat(problems)
    elsif (first = problems.first)
      raise Shotgun::Error, "session #{printable(first.record["id"].to_s)}: " \
                            "#{first.kind == :dirty ? "has uncommitted changes" : printable(first.detail.to_s)}; held back"
    end
    sources.each do |record, clone|
      id = record["id"]
      next empty << record unless clone

      begin
        tmp = "#{TMP}/#{id}-#{Process.pid}"
        made << tmp
        fetch(repo_dir, clone, tmp, wrap)
        sha = git(repo_dir, "rev-parse", "--verify", "#{tmp}^{commit}").strip
        commits = Integer(git(repo_dir, "rev-list", "--count", "#{record["base"]}..#{sha}").strip)
        if commits.zero?
          delete_ref(repo_dir, made.pop)
          next empty << record
        end
        subject = printable(git(repo_dir, "log", "-1", "--format=%s", sha).chomp)
        item = Item.new(record: record, clone: clone, tmp_ref: tmp, sha: sha, commits: commits, subject: subject)
        existing = ref_sha(repo_dir, "refs/heads/#{item.branch}")
        if existing && existing != sha
          raise Shotgun::Error, "#{item.branch} already exists at #{existing[0, 12]}; not moving it"
        end
        item.signatures = signatures(repo_dir, record["base"], sha, record["signing"]) if record["signing"].is_a?(Hash)
        items << item
      rescue StandardError => e
        # not only Shotgun::Error: Integer() on odd git output or an Errno from
        # Open3 must not take the other sessions down with this one
        why = e.is_a?(Shotgun::Error) ? e.message : "#{e.class}: #{e.message}"
        line = "session #{printable(id.to_s)}: #{printable(why)}"
        failures << line
        delete_ref(repo_dir, made.delete(tmp)) if made.include?(tmp)
      end
    end
    done = true
    [items, empty]
  ensure
    # an exception escaping the loop (e.g. from delete_ref) leaves no temp refs behind; on success the
    # items' refs stay for create_branches
    made.each { |ref| delete_ref(repo_dir, ref) } unless done
  end

  # Resolves each record's volume once and checks every existing clone
  # before anything is fetched. Every record gets its own independent check,
  # so one run reports every session that needs attention; a clone that fails
  # check_clone is never handed to the inspector, and an inspection failure
  # is never taken for a clean (or a dirty) result.
  # @return [Array(Array<Array(Hash, String)>, Array<Problem>)] the clean
  #   [record, clone] pairs (clone is nil when the volume is gone), and one
  #   Problem per dirty or uninspectable session, in record order
  def self.preflight(records, mountpoint:, wrap:)
    sources = []
    problems = []
    records.each do |record|
      clone = nil
      clone = mountpoint.call(record.fetch("volume"))
      sources << [record, clone]
      next unless clone # positively gone: nothing left to deliver

      check_clone(clone, wrap: wrap)
      problems << Problem.new(record: record, kind: :dirty, mountpoint: clone) if Shotgun::WorkspaceStatus.dirty?(clone, wrap: wrap)
    rescue StandardError => e
      # not only Shotgun::Error: an Errno from Open3 (missing wrapper) or a
      # KeyError from a corrupt record is about this one session, which is
      # held back like any uninspectable one; the rest still deliver
      detail = e.is_a?(Shotgun::Error) ? e.message : "#{e.class}: #{e.message}"
      problems << Problem.new(record: record, kind: :inspection_error, detail: detail, mountpoint: clone)
    end
    sources.reject! { |record, _| problems.any? { |p| p.record.equal?(record) } }
    [sources, problems]
  end

  # @param problems [Array<Problem>] held-back sessions from prepare
  # @return [Array<String>] the stderr lines for held-back sessions, each
  #   with the "shotgun: " prefix: one per problem, in order, then the shared
  #   summary; empty when nothing is held back. Session ids and error
  #   details are sanitized, since both can carry agent-influenced text. A
  #   failed inspection is worded apart from uncommitted work: it is never a
  #   finding of either.
  def self.held_back_lines(problems)
    return [] if problems.empty?

    shared = shared_lookup_failure(problems)
    lines = problems.flat_map do |problem|
      next [] if shared && shared[:members].any? { |m| m.equal?(problem) } && !problem.equal?(shared[:members].first)
      next [shared[:line]] if shared && problem.equal?(shared[:members].first)

      id = printable(problem.record["id"].to_s)
      head =
        if problem.kind == :dirty
          "shotgun: warning: session #{id} has uncommitted changes; held back, not delivered."
        else
          "shotgun: session #{id}: cannot inspect workspace: #{printable(problem.detail.to_s.strip)}; held back, not delivered."
        end
      [head, *peek_lines(problem.mountpoint)]
    end
    lines << "shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them."
  end

  # When podman itself is missing or broken, the volume lookup fails the same
  # way for every session; naming it once beats a wall of identical errors.
  # Only when two or more sessions failed at the lookup (no mountpoint) with
  # the same detail, ignoring their own volume name.
  # @return [Hash, nil] :members (the problems) and :line, or nil
  def self.shared_lookup_failure(problems)
    failed = problems.select { |p| p.kind == :inspection_error && p.mountpoint.nil? }
    detail = ->(p) { normalise_volume(p.detail.to_s.strip, p.record["volume"].to_s) }
    return nil if failed.size < 2 || failed.map(&detail).uniq.size > 1

    ids = failed.map { |p| printable(p.record["id"].to_s) }.join(", ")
    { members: failed,
      line: "shotgun: cannot inspect #{failed.size} sessions (#{ids}): #{printable(detail.call(failed.first))}; held back, not delivered." }
  end

  # Replaces the session's own volume name with "<volume>", only where it is
  # a whole token (not inside a longer name or word).
  def self.normalise_volume(text, volume)
    return text if volume.empty?

    text.gsub(/(?<![\w.-])#{Regexp.escape(volume)}(?![\w.-])/, "<volume>")
  end

  # Read-only way to look at a held-back workspace: only a listing, run under
  # `podman unshare` because the files belong to the session's subuid, with
  # `ls -b` escaping agent-chosen names. Reading file contents is deliberately
  # not suggested: `cat` would print agent-written bytes (escape sequences)
  # raw and follow symlinks. Git is never suggested either, since running it
  # in an agent-written workspace would run the agent's config and hooks on
  # the host. The path is shell-quoted and stripped of control characters.
  # @param mountpoint [String, nil] the workspace path, nil when unknown
  # @return [Array<String>] the "shotgun:   " detail lines for one session
  def self.peek_lines(mountpoint)
    return ["shotgun:   no way to look at it from here is available"] if mountpoint.nil? || mountpoint.empty?

    path = printable(mountpoint)
    [
      "shotgun:   workspace: #{path}",
      "shotgun:   to look at it: #{Shellwords.join(['podman', 'unshare', 'ls', '-lAb', '--', path])}"
    ]
  end

  # Phase 2. Per item: `git update-ref refs/heads/shotgun/<id> <sha> ""`,
  # where the empty old value means the ref must not exist, so creation is
  # atomic and never fast-forwards. A branch that already points at <sha> (a
  # concurrent deliver won) counts as delivered. Then the temp ref goes.
  # Items are independent: one that can't land (a branch planted or moved
  # since prepare, a ref write error) is skipped, its temp ref removed, and
  # the rest still land, so one bad session never strands the others. All
  # failures are reported together once every item has been tried.
  # @param repo_dir [String]  @param items [Array<Item>] from prepare
  # @yield [Item] after each branch is created, so the caller can mark and print it
  # @return [void]
  # @raise [Failed] after the loop, one single-line failure per item that
  #   failed, each naming its branch
  def self.create_branches(repo_dir, items)
    failures = []
    items.each do |item|
      landed = false
      begin
        ref = "refs/heads/#{item.branch}"
        _out, err, status = Open3.capture3("git", "-C", repo_dir, "update-ref", ref, item.sha, "")
        current = status.success? ? item.sha : ref_sha(repo_dir, ref)
        landed = current == item.sha
        unless landed
          why = current ? "#{item.branch} already exists at #{current[0, 12]}; not moving it" : "cannot create #{item.branch}: #{printable(err.strip)}"
          failures << session_line(item.record["id"], why)
        end
      ensure
        # per item, so any exception (a non-Shotgun error from the ref write)
        # still removes this item's temp ref, whatever the order
        delete_ref(repo_dir, item.tmp_ref)
      end
      yield item if landed && block_given?
    end
    raise Failed, failures unless failures.empty?
  ensure
    # a raising caller block aborts the rest; their temp refs must not leak.
    # delete_ref is idempotent, so refs already removed are harmless.
    items.each { |i| delete_ref(repo_dir, i.tmp_ref) }
  end

  # One failure line for a session, in the single format every deliver
  # failure shares: "session <id>: <what happened>". Untouched sessions
  # (prepare failures, refused or failed branch creation) say what blocked
  # them; a session whose branch landed but whose record is still pending
  # says "landed, but ...".
  # @param id [String]  @param message [String]  @return [String]
  def self.session_line(id, message) = "session #{printable(id.to_s)}: #{message}"

  # @param item [Item]  @param why [String]  @return [String]
  def self.unmarked_line(item, why)
    session_line(item.record["id"], "#{item.branch} landed, but its session record could not be marked delivered: #{why}")
  end

  # @param failures [Array<String>] from prepare and Failed
  # @return [Array<String>] one "shotgun: " stderr line per failure, with
  #   terminal control characters (newlines included) replaced
  def self.failure_lines(failures) = failures.map { |f| "shotgun: #{printable(f.to_s)}" }

  # @param count [Integer] sessions with commits  @return [String]
  def self.header(count)
    "→ delivering agent work from #{count} completed session#{"s" unless count == 1}:"
  end

  # @param item [Item]  @param width [Integer] commit-label column width, so rows line up
  # @return [String] '    shotgun/<id>  3 commits  "subject"'
  def self.line(item, width = 0)
    "    #{item.branch}  #{signature_label(item.commits, item.signatures).ljust(width)}  #{item.subject.inspect}"
  end

  # @param items [Array<Item>]  @return [Integer] the width line should pad to
  def self.width(items)
    items.map { |i| signature_label(i.commits, i.signatures).length }.max || 0
  end

  # @param count [Integer] branches created  @param repo [String]  @return [String]
  def self.footer(count, repo)
    "  delivered #{count} branch#{"es" unless count == 1} to #{repo}"
  end

  def self.commit_label(n) = "#{n} commit#{"s" unless n == 1}"

  # Absolute path to a program that exits non-zero without output, for pinning
  # git's gpg verifiers; no PATH lookup. A path that doesn't exist also fails.
  def self.noop_program
    %w[/usr/bin/false /bin/false].find { |p| File.file?(p) && File.executable?(p) } || "/nonexistent/shotgun-false"
  end

  # With the verifiers pinned to a no-op, a PGP or X.509 signature reads as
  # "N" like an unsigned commit; the gpgsig header tells them apart.
  def self.carries_signature?(repo_dir, hash)
    raw, _err, status = Open3.capture3("git", "-C", repo_dir, "cat-file", "commit", hash)
    status.success? && raw.split("\n\n", 2).first.to_s.match?(/^gpgsig(-sha256)? /)
  end

  # Longest the per-session signature check may run. The agent decides how
  # many commits base..sha holds and git runs ssh-keygen for each signed one,
  # so a runaway session must not hold up every other session's delivery.
  SIGNATURE_TIMEOUT = 60

  # Longest an unchecked reason that quotes git's stderr may be. The agent
  # controls the commit objects git complains about.
  REASON_LIMIT = 80

  # Verifies base..sha on the host, against the session record's own public
  # key (so a later rotation or removal doesn't change the verdict). Reads
  # only objects already in the host repo; never raises: a host that can't
  # verify yields [:unchecked, reason] and the delivery goes ahead (D14: the
  # verdict is advisory). The reason is a short lowercase phrase that is safe
  # to print and store.
  # @param signing [Hash] the record's "signing"
  # @param timeout [Numeric] seconds before git and its children are killed
  # @return [Hash{Symbol=>Integer}, Array(Symbol, String)] {agent:, unsigned:, other:},
  #   or [:unchecked, reason]
  def self.signatures(repo_dir, base, sha, signing, keygen: "ssh-keygen", timeout: SIGNATURE_TIMEOUT)
    key = signing["public_key"]
    fingerprint = signing["fingerprint"]
    return [:unchecked, "no key recorded"] unless key.is_a?(String) && fingerprint.is_a?(String)
    return [:unchecked, "ssh-keygen not found"] unless executable?(keygen)
    return [:unchecked, "key has control characters"] if key.empty? || key.match?(/[[:cntrl:]]/) || fingerprint.match?(/[[:cntrl:]]/)

    Tempfile.create("shotgun-signers", Dir.tmpdir) do |f|
      f.chmod(0o600)
      f.write("* #{key}\n")
      f.flush
      result = capture_bounded(
        "git", "-C", repo_dir, "-c", "gpg.format=ssh", "-c", "gpg.ssh.allowedSignersFile=#{f.path}",
        # git picks the verifier from the signature's armor, so an agent-written PGP or X.509 gpgsig would
        # otherwise run the host's gpg/gpgsm on attacker bytes. Pin both to a no-op.
        "-c", "gpg.program=#{noop_program}", "-c", "gpg.x509.program=#{noop_program}",
        "-c", "gpg.ssh.program=#{keygen}", "log", "--no-show-signature", "--format=%H%x09%G?%x09%GF", "#{base}..#{sha}",
        timeout: timeout
      )
      return [:unchecked, "timed out"] if result.nil?

      out, err, status = result
      return [:unchecked, git_failure_reason(err)] unless status.success?

      counts = {agent: 0, unsigned: 0, other: 0}
      out.each_line do |l|
        hash, code, fp = l.chomp.split("\t", 3)
        if code == "N" then counts[hash && carries_signature?(repo_dir, hash) ? :other : :unsigned] += 1
        elsif code == "G" && fp == fingerprint then counts[:agent] += 1
        else counts[:other] += 1
        end
      end
      counts
    end
  rescue SystemCallError, IOError => e
    [:unchecked, "i/o error (#{e.class.name.split("::").last})"]
  end

  # Open3.capture3 with a deadline. The child leads its own process group so
  # a timeout can take git's ssh-keygen children down with it: TERM to the
  # group, KILL if it lingers, then reap so nothing is left a zombie.
  # @return [Array(String, String, Process::Status), nil] nil on timeout
  def self.capture_bounded(*argv, timeout:)
    Open3.popen3(*argv, pgroup: true) do |stdin, stdout, stderr, waiter|
      stdin.close
      readers = [stdout, stderr].map do |io|
        Thread.new { io.read }.tap { |t| t.report_on_exception = false }
      end
      if waiter.join(timeout)
        [readers[0].value, readers[1].value, waiter.value]
      else
        kill_group(waiter)
        nil
      end
    end
  end

  # @param waiter [Process::Waiter] a pgroup leader's wait thread
  def self.kill_group(waiter)
    pgid = waiter.pid
    # git exiting on TERM says nothing about its children, so KILL the group
    # either way; ESRCH just means nobody is left.
    %w[TERM KILL].each do |sig|
      begin
        Process.kill(sig, -pgid)
      rescue Errno::ESRCH, Errno::EPERM
        break
      end
      waiter.join(2) if sig == "TERM"
    end
    waiter.join
  end

  # @param err [String] git's stderr  @return [String] "git log failed", plus
  #   its first line when there is one, with control characters replaced and
  #   the length capped
  def self.git_failure_reason(err)
    line = printable(err.to_s.lines.first.to_s.strip)[0, REASON_LIMIT].strip
    line.empty? ? "git log failed" : "git log failed (#{line})"
  end

  # git reports a commit it can't verify as unsigned-or-bad without failing
  # when the program is missing, so check for it up front.
  def self.executable?(program)
    Shotgun::Signing.runnable?(program)
  end

  def self.unchecked?(signatures) = signatures.is_a?(Array) && signatures.first == :unchecked

  # @param commits [Integer]  @param signatures [Hash, Array, nil]
  # @return [String] "3 commits, all signed by agent key" and the like; nil
  #   signatures is today's bare commit label
  def self.signature_label(commits, signatures)
    return commit_label(commits) if signatures.nil?
    return "#{commit_label(commits)}, signatures not checked (#{signatures[1]})" if unchecked?(signatures)

    agent, unsigned, other = signatures.values_at(:agent, :unsigned, :other)
    one = commits == 1
    tail =
      if agent == commits then one ? "signed by agent key" : "all signed by agent key"
      elsif unsigned == commits then one ? "unsigned" : "none signed"
      elsif other == commits then one ? "not signed by agent key" : "none signed by agent key"
      else [("#{unsigned} unsigned" if unsigned.positive?), ("#{other} not signed by agent key" if other.positive?)].compact.join(", ")
      end
    "#{commit_label(commits)}, #{tail}"
  end

  # What deliver writes when a session's branch lands: Session.mark_delivered,
  # plus the verdict counts when the item has one, or {"unchecked" => reason}
  # (so "signatures" is always an object) when the host couldn't verify.
  # @param item [Item]  @return [Hash]
  def self.delivered_record(item)
    record = Shotgun::Session.mark_delivered(item.record)
    if unchecked?(item.signatures)
      return record.merge("signatures" => {"unchecked" => item.signatures[1]})
    end
    return record unless item.signatures.is_a?(Hash)

    record.merge("signatures" => item.signatures.transform_keys(&:to_s))
  end

  # The subject is agent-written; keep terminal control sequences out of the
  # user's terminal.
  def self.printable(text) = text.gsub(/[[:cntrl:]]/, "?")

  # Host git reads the clone only here, as upload-pack's source. upload-pack
  # runs no hooks or core.fsmonitor and ignores a repo-level
  # uploadpack.packObjectsHook; --strict stops it from trying <path>/.git or
  # <path>.git instead of the git dir check_clone vetted. --no-recurse-submodules
  # keeps host submodule config from fetching remotes (a No Go);
  # transfer.fsckObjects checks every object the agent wrote.
  def self.fetch(repo_dir, clone, tmp, wrap)
    upload_pack = Shellwords.join([*wrap, "git", "upload-pack", "--strict"])
    git(repo_dir, "-c", "transfer.fsckObjects=true", "fetch", "--quiet", "--no-tags",
        "--no-write-fetch-head", "--no-recurse-submodules", "--upload-pack", upload_pack,
        File.join(clone, ".git"), "+HEAD:#{tmp}")
  end

  # @return [String, nil] the SHA ref points at, nil when it doesn't exist
  def self.ref_sha(repo_dir, ref)
    out, _err, status = Open3.capture3("git", "-C", repo_dir, "rev-parse", "--verify", "--quiet", ref)
    status.success? ? out.strip : nil
  end

  def self.delete_ref(repo_dir, ref)
    Open3.capture3("git", "-C", repo_dir, "update-ref", "-d", ref)
  end

  # @return [String] stdout  @raise [Shotgun::Error] with git's stderr
  def self.git(repo_dir, *args)
    out, err, status = Open3.capture3("git", "-C", repo_dir, *args)
    unless status.success?
      verb = args.find { |a| !a.start_with?("-") && !a.include?("=") }
      raise Shotgun::Error, "git #{verb} failed: #{err.strip}"
    end

    out
  end

  private_class_method :preflight, :commit_label, :executable?, :shared_lookup_failure, :normalise_volume, :printable, :fetch, :ref_sha, :delete_ref, :git
end
