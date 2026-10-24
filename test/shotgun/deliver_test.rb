require_relative "../test_helper"
require "minitest/mock"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

# Real git repos in a tmpdir. A "session volume" is a plain directory holding
# the agent's clone, reached through an injected mountpoint lookup, and read
# without podman unshare (wrap: []).
class Shotgun::DeliverTest < Minitest::Test
  GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"].freeze

  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @host = File.join(@tmp, "host")
    system(*GIT, "init", "-q", "-b", "master", @host, exception: true)
    system(*GIT, "-C", @host, "commit", "-q", "--allow-empty", "-m", "base", exception: true)
    @base = rev(@host, "HEAD")
    @volumes = {}
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def test_check_clone_rejects_redirects
    clone = session("20260927-084215-aaaa", commits: 1)[:clone]
    Shotgun::Deliver.check_clone(clone)

    other = File.join(@host, ".git")
    cases = {
      "is a symlink" => ->(g) { FileUtils.rm_rf(g); File.symlink(other, g) },
      "is not a directory" => ->(g) { FileUtils.rm_rf(g); File.write(g, "gitdir: #{other}\n") },
      "is missing" => ->(g) { FileUtils.rm_rf(g) },
      "has a commondir redirect" => ->(g) { File.write(File.join(g, "commondir"), other) },
      "has a objects/info/alternates redirect" =>
        ->(g) { File.write(File.join(g, "objects", "info", "alternates"), File.join(other, "objects")) },
      "contains a symlink (objects)" =>
        ->(g) { FileUtils.rm_rf(File.join(g, "objects")); File.symlink(File.join(other, "objects"), File.join(g, "objects")) }
    }
    cases.each_with_index do |(reason, poison), i|
      clone = session("20260927-0842#{format("%02d", i)}-bbbb", commits: 1)[:clone]
      poison.call(File.join(clone, ".git"))
      err = assert_raises(Shotgun::Error, reason) { Shotgun::Deliver.check_clone(clone) }
      assert_includes err.message, reason
    end
  end

  def test_prepare_counts_from_base
    two = session("20260927-110000-aaaa", commits: 2)
    none = session("20260927-100000-bbbb", commits: 0)
    # the agent switched back to master and committed there: HEAD counts
    moved = session("20260927-090000-cccc", commits: 0)
    system(*GIT, "-C", moved[:clone], "switch", "-q", "master", exception: true)
    commit(moved[:clone], "on master")

    items, empty = prepare([two, none, moved].map { |s| s[:record] })

    assert_equal [two[:record]["id"], moved[:record]["id"]], items.map { |i| i.record["id"] }
    assert_equal [2, 1], items.map(&:commits)
    assert_equal ["agent 2", "on master"], items.map(&:subject)
    assert_equal rev(two[:clone], "HEAD"), items.first.sha
    assert_equal [none[:record]], empty
    assert_equal items.map(&:tmp_ref).sort, tmp_refs
    assert_equal "shotgun/#{two[:record]["id"]}", items.first.branch
  end

  def test_prepare_treats_a_missing_volume_as_empty
    s = session("20260927-110000-aaaa", commits: 1)
    @volumes.delete(s[:record]["volume"])
    assert_equal [[], [s[:record]]], prepare([s[:record]])
    assert_empty tmp_refs
  end

  def test_prepare_failure_leaves_no_trace
    good = session("20260927-110000-aaaa", commits: 1)
    bad = session("20260927-100000-bbbb", commits: 1)
    File.write(File.join(bad[:clone], ".git", "commondir"), File.join(@host, ".git"))

    err = assert_raises(Shotgun::Deliver::Blocked) { prepare([good[:record], bad[:record]]) }
    assert_equal [[bad[:record], :inspection_error]], err.problems.map { |p| [p.record, p.kind] }
    assert_match(/commondir/, err.problems.first.detail)
    assert_empty tmp_refs
    assert_empty shotgun_branches
  end

  def test_prepare_refuses_a_dirty_batch_before_fetching
    clean = session("20260927-130000-aaaa", commits: 1)
    dirty = session("20260927-120000-bbbb", commits: 2)
    File.write(File.join(dirty[:clone], "unfinished.txt"), "x")
    dirty_none = session("20260927-110000-cccc", commits: 0)
    File.write(File.join(dirty_none[:clone], "README"), "staged")
    system("git", "-C", dirty_none[:clone], "add", "README", exception: true)
    empty = session("20260927-100000-dddd", commits: 0)
    gone = session("20260927-090000-eeee", commits: 1)
    @volumes.delete(gone[:record]["volume"])
    records = [clean, dirty, dirty_none, empty, gone].map { |s| s[:record] }
    before = Marshal.load(Marshal.dump(records))
    lookups = Hash.new(0)
    mountpoint = ->(v) { lookups[v] += 1; @volumes[v] }

    fetches = 0
    err = Shotgun::Deliver.stub(:fetch, ->(*) { fetches += 1 }) do
      assert_raises(Shotgun::Deliver::Blocked) do
        Shotgun::Deliver.prepare(@host, records, mountpoint: mountpoint, wrap: [], failures: [])
      end
    end
    assert_equal [[dirty[:record], :dirty, nil], [dirty_none[:record], :dirty, nil]],
                 err.problems.map { |p| [p.record, p.kind, p.detail] }
    assert_equal "delivery blocked; no sessions were delivered", err.message
    assert_equal 0, fetches, "nothing is fetched while any session is dirty"
    assert_equal [1] * 5, records.map { |r| lookups[r["volume"]] }, "each volume is looked up once"
    assert_equal before, records, "no record is changed"
    assert_empty tmp_refs
    assert_empty shotgun_branches
  end

  def test_prepare_collects_every_independent_problem
    unsafe = session("20260927-140000-aaaa", commits: 1)
    File.write(File.join(unsafe[:clone], ".git", "commondir"), File.join(@host, ".git"))
    File.write(File.join(unsafe[:clone], "dirty-too.txt"), "x") # never inspected
    corrupt = session("20260927-130000-bbbb", commits: 0)
    File.write(File.join(corrupt[:clone], ".git", "index"), "garbage")
    lookup = session("20260927-120000-cccc", commits: 1)
    dirty = session("20260927-110000-dddd", commits: 1)
    File.write(File.join(dirty[:clone], "a.txt"), "x")
    clean = session("20260927-100000-eeee", commits: 1)
    mountpoint = lambda do |v|
      raise Shotgun::Error, "podman volume inspect #{v} failed: boom" if v == lookup[:record]["volume"]

      @volumes[v]
    end

    inspected = []
    real = Shotgun::WorkspaceStatus.method(:dirty?)
    err = Shotgun::WorkspaceStatus.stub(:dirty?, ->(c, **kw) { inspected << c; real.call(c, **kw) }) do
      assert_raises(Shotgun::Deliver::Blocked) do
        Shotgun::Deliver.prepare(@host, [unsafe, corrupt, lookup, dirty, clean].map { |s| s[:record] },
                                 mountpoint: mountpoint, wrap: [], failures: [])
      end
    end
    assert_equal [[unsafe, :inspection_error], [corrupt, :inspection_error], [lookup, :inspection_error], [dirty, :dirty]]
                   .map { |s, kind| [s[:record], kind] },
                 err.problems.map { |p| [p.record, p.kind] }
    details = err.problems.map(&:detail)
    assert_match(/commondir redirect/, details[0])
    assert_match(/cannot check the workspace for uncommitted changes/, details[1])
    assert_match(/boom/, details[2])
    assert_nil details[3]
    details.compact.each { |d| refute_match(/session 2026/, d, "the session id is added once, when rendered") }
    assert_equal [corrupt, dirty, clean].map { |s| s[:clone] }, inspected, "an unsafe clone is never inspected"
    assert_empty tmp_refs
  end

  def test_prepare_refuses_an_existing_mountpoint_without_a_clone
    s = session("20260927-110000-aaaa", commits: 1)
    FileUtils.rm_rf(File.join(s[:clone], ".git"))
    err = assert_raises(Shotgun::Deliver::Blocked) { prepare([s[:record]]) }
    assert_equal [:inspection_error], err.problems.map(&:kind)
    assert_match(/is missing/, err.problems.first.detail)
  end

  def test_blocked_lines
    rec = ->(id) { { "id" => id } }
    dirty = Shotgun::Deliver::Problem.new(record: rec["a1"], kind: :dirty)
    dirty2 = Shotgun::Deliver::Problem.new(record: rec["b2"], kind: :dirty)
    error = Shotgun::Deliver::Problem.new(record: rec["c\e[2J3"], kind: :inspection_error,
                                          detail: "git status failed: \e]0;pwned\a bad\nindex\n")
    summary = [
      "shotgun: delivery blocked; no sessions were delivered. Existing session storage has been kept.",
      "shotgun: keep the session storage to preserve any remaining work; do not remove it yet."
    ]
    dirty_hint = "shotgun: resolve the uncommitted work in the affected session workspaces, then rerun shotgun deliver."
    error_hint = "shotgun: resolve the workspace inspection errors before retrying delivery."

    assert_equal [
      "shotgun: warning: session a1 has uncommitted changes; its work remains undelivered.",
      "shotgun: warning: session b2 has uncommitted changes; its work remains undelivered.",
      *summary, dirty_hint
    ], Shotgun::Deliver.blocked_lines(Shotgun::Deliver::Blocked.new([dirty, dirty2]))

    lines = Shotgun::Deliver.blocked_lines(Shotgun::Deliver::Blocked.new([error]))
    assert_equal ["shotgun: session c?[2J3: cannot inspect workspace: git status failed: ?]0;pwned? bad?index", *summary, error_hint], lines
    lines.each { |l| refute_match(/[[:cntrl:]]/, l) }
    refute(lines.any? { |l| l.include?("warning") }, "an inspection failure is not a finding of uncommitted work")

    mixed = Shotgun::Deliver.blocked_lines(Shotgun::Deliver::Blocked.new([error, dirty]))
    assert_equal [lines.first, Shotgun::Deliver.blocked_lines(Shotgun::Deliver::Blocked.new([dirty])).first,
                  *summary, dirty_hint, error_hint], mixed
    assert_equal 1, mixed.count { |l| l.include?("delivery blocked") }
  end

  def test_prepare_delivers_a_session_with_only_ignored_output
    s = session("20260927-110000-aaaa", commits: 1)
    File.write(File.join(s[:clone], ".git", "info", "exclude"), "build/\n")
    FileUtils.mkdir_p(File.join(s[:clone], "build"))
    File.write(File.join(s[:clone], "build", "out"), "x")
    items, empty = prepare([s[:record]])
    assert_equal [1], items.map(&:commits)
    assert_empty empty
  end

  def test_prepare_refuses_a_branch_that_exists_elsewhere
    s = session("20260927-110000-aaaa", commits: 1)
    system("git", "-C", @host, "branch", "shotgun/20260927-110000-aaaa", @base, exception: true)
    err = assert_raises(Shotgun::Error) { prepare([s[:record]]) }
    assert_match(/already exists/, err.message)
    assert_empty tmp_refs
  end

  def test_prepare_isolates_a_session_whose_branch_exists_elsewhere
    a = session("20260927-120000-aaaa", commits: 1)
    b = session("20260927-110000-bbbb", commits: 1)
    c = session("20260927-100000-cccc", commits: 1)
    system("git", "-C", @host, "branch", "shotgun/20260927-120000-aaaa", @base, exception: true)

    failures = []
    items, empty = Shotgun::Deliver.prepare(@host, [a, b, c].map { |s| s[:record] },
                                            mountpoint: ->(v) { @volumes[v] }, wrap: [], failures: failures)
    assert_equal %w[shotgun/20260927-110000-bbbb shotgun/20260927-100000-cccc], items.map(&:branch)
    assert_empty empty
    assert_equal 1, failures.size
    assert_match(/\Asession 20260927-120000-aaaa: shotgun\/20260927-120000-aaaa already exists/, failures.first)
    assert_equal ["refs/shotgun-deliver/20260927-110000-bbbb-#{Process.pid}",
                  "refs/shotgun-deliver/20260927-100000-cccc-#{Process.pid}"].sort, tmp_refs.sort
  end

  def bad_base(session)
    bad = session[:record].dup
    bad.define_singleton_method(:[]) { |k| (k == "base") ? raise(ArgumentError, "boom") : super(k) }
    bad
  end

  # An Errno from Open3 (podman unshare / sh not exec-able) or any other
  # non-Shotgun error during preflight blocks that session instead of
  # crashing the run.
  def test_preflight_turns_non_shotgun_errors_into_inspection_problems
    a = session("20260927-120000-aaaa", commits: 1)
    b = session("20260927-110000-bbbb", commits: 1)
    calls = 0
    flaky = ->(*) { (calls += 1) == 1 ? raise(Errno::ENOENT, "sh") : false }
    err = Shotgun::WorkspaceStatus.stub(:dirty?, flaky) do
      assert_raises(Shotgun::Deliver::Blocked) { prepare([a[:record], b[:record]]) }
    end
    assert_equal [[a[:record], :inspection_error]], err.problems.map { |p| [p.record, p.kind] }
    assert_match(/Errno::ENOENT/, err.problems.first.detail)
    assert_empty tmp_refs
  end

  # With a collector, an unexpected StandardError is that session's failure
  # like a Shotgun::Error, and the other sessions still prepare.
  def test_prepare_isolates_an_unexpected_error_in_one_session
    a = session("20260927-120000-aaaa", commits: 1)
    b = session("20260927-110000-bbbb", commits: 1)
    c = session("20260927-100000-cccc", commits: 1)
    failures = []
    items, = Shotgun::Deliver.prepare(@host, [a[:record], bad_base(b), c[:record]],
                                      mountpoint: ->(v) { @volumes[v] }, wrap: [], failures: failures)
    assert_equal %w[shotgun/20260927-120000-aaaa shotgun/20260927-100000-cccc], items.map(&:branch)
    assert_equal ["session 20260927-110000-bbbb: ArgumentError: boom"], failures
    assert_equal items.map(&:tmp_ref).sort, tmp_refs.sort
  end

  def test_create_branches_raises_structured_single_line_failures
    a = session("20260927-110000-aaaa", commits: 1)
    b = session("20260927-100000-bbbb", commits: 1)
    items, = prepare([a[:record], b[:record]])
    hook = File.join(@host, ".git", "hooks", "reference-transaction")
    File.write(hook, "#!/bin/sh\n[ \"$1\" = prepared ] || exit 0\ngrep -q ' refs/heads/' || exit 0\necho 'one\ntwo' >&2\nexit 1\n")
    File.chmod(0o755, hook)
    err = assert_raises(Shotgun::Deliver::Failed) { Shotgun::Deliver.create_branches(@host, items) }
    assert_equal 2, err.failures.size
    err.failures.each { |f| refute_match(/\n/, f) }
    assert_match(/\Asession 20260927-110000-aaaa: cannot create shotgun\/20260927-110000-aaaa: /, err.failures[0])
    assert_match(/\Asession 20260927-100000-bbbb: cannot create shotgun\/20260927-100000-bbbb: /, err.failures[1])
    assert_empty tmp_refs
  end

  def test_create_branches_removes_unlanded_temp_refs_even_when_block_raises
    a = session("20260927-110000-aaaa", commits: 1)
    b = session("20260927-100000-bbbb", commits: 1)
    items, = prepare([a[:record], b[:record]])
    assert_raises(RuntimeError) { Shotgun::Deliver.create_branches(@host, items.reverse) { raise "boom" } }
    assert_empty tmp_refs
  end

  def test_create_branch_is_atomic
    a = session("20260927-110000-aaaa", commits: 2)
    b = session("20260927-100000-bbbb", commits: 1)
    items, = prepare([a[:record], b[:record]])

    # planted after prepare: an ancestor of the item's sha, which a
    # fast-forward would happily move; it must stay where it is
    ancestor = rev(a[:clone], "HEAD~1")
    system("git", "-C", @host, "update-ref", "refs/heads/shotgun/20260927-110000-aaaa", ancestor, exception: true)
    yielded = []
    err = assert_raises(Shotgun::Error) { Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i } }
    assert_match(/shotgun\/20260927-110000-aaaa already exists/, err.message)
    assert_equal ancestor, rev(@host, "shotgun/20260927-110000-aaaa"), "a planted branch is never moved"
    # one session's failure doesn't stop the others from landing
    assert_equal ["shotgun/20260927-100000-bbbb"], yielded.map(&:branch)
    assert_equal items[1].sha, ref(@host, "refs/heads/shotgun/20260927-100000-bbbb")
    assert_empty tmp_refs

    # a branch already at <sha> (a concurrent deliver won) counts as delivered
    yielded.clear
    system("git", "-C", @host, "update-ref", "-d", "refs/heads/shotgun/20260927-100000-bbbb", exception: true)
    items, = prepare([b[:record]])
    system("git", "-C", @host, "update-ref", "refs/heads/shotgun/20260927-100000-bbbb", items.first.sha, exception: true)
    Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i }
    assert_equal items, yielded
    assert_empty tmp_refs
  end

  # A caller block that raises (the record write) aborts the batch; no temp ref
  # may survive, whatever the error class.
  [Shotgun::Error.new("boom"), Errno::ENOSPC.new].each do |error|
    define_method("test_raising_block_leaves_no_temp_refs_#{error.class.name.gsub("::", "_").downcase}") do
      a = session("20260927-110000-aaaa", commits: 1)
      b = session("20260927-100000-bbbb", commits: 1)
      items, = prepare([a[:record], b[:record]])
      assert_equal 2, tmp_refs.size
      assert_raises(error.class) { Shotgun::Deliver.create_branches(@host, items) { |_i| raise error } }
      assert_empty tmp_refs
    end
  end

  # N sessions of one repo, launched at once: ids, branches and volumes never
  # collide, and records written from many threads all survive.
  def test_concurrent_sessions_get_distinct_names_and_records
    time = Time.now
    # the suffix is 16 random bits, so a same-second collision is possible
    # (about 1e-4 for four launches); injected suffixes keep this deterministic
    ids = %w[aaaa bbbb cccc dddd].map { |suffix| Thread.new { Shotgun::Session.id(time, suffix) } }.map(&:value)
    assert_equal ids.size, ids.uniq.size, "same-second ids differ by their suffix"
    records = ids.map { |id| Shotgun::Session.new_record(@host, id: id, base: @base) }
    assert_equal 4, records.map { |r| r["branch"] }.uniq.size
    assert_equal 4, records.map { |r| r["volume"] }.uniq.size
    dir = File.join(@tmp, "sessions")
    records.map { |r| Thread.new { Shotgun::Session.write(dir, r) } }.each(&:join)
    assert_equal records.map { |r| r["id"] }.sort, Shotgun::Session.all(dir).map { |r| r["id"] }.sort
    assert_empty Dir.glob(File.join(dir, "*.tmp"))
  end

  # Four sessions delivered in one batch, and the same batch delivered again by
  # a racing second deliver: every branch lands exactly once, no temp refs
  # survive, and the loser of each race counts the branch as delivered.
  def test_concurrent_delivers_of_the_same_batch_converge
    sessions = %w[20260927-110000-aaaa 20260927-110000-bbbb 20260927-110000-cccc 20260927-110000-dddd].map do |id|
      session(id, commits: 2)
    end
    records = sessions.map { |s| s[:record] }
    # Real delivers are separate processes (temp refs are named <id>-<pid>), so
    # fork; two threads in one process would share temp refs and race for real.
    # A gate pipe releases both children together to force the overlap.
    gate_r, gate_w = IO.pipe
    workers = Array.new(2) do
      out_r, out_w = IO.pipe
      pid = fork do
        gate_w.close
        out_r.close
        gate_r.read
        begin
          items, = prepare(records)
          landed = []
          Shotgun::Deliver.create_branches(@host, items) { |i| landed << i.branch }
          out_w.write(JSON.generate("landed" => landed))
        rescue Exception => e # rubocop:disable Lint/RescueException
          out_w.write(JSON.generate("error" => "#{e.class}: #{e.message}"))
        ensure
          out_w.close
          exit!(0) # skip minitest's at_exit in the child
        end
      end
      out_w.close
      [pid, out_r]
    end
    gate_r.close
    gate_w.close
    pids = workers.map(&:first)
    assert_equal 2, pids.uniq.size
    results = workers.map do |pid, out_r|
      body = out_r.read
      Process.wait(pid)
      parsed = JSON.parse(body)
      assert_nil parsed["error"], "a racing deliver failed"
      parsed["landed"]
    end
    assert_equal records.map { |r| r["branch"] }.sort, results.first.sort
    assert_equal records.map { |r| r["branch"] }.sort, results.last.sort
    assert_equal records.map { |r| "refs/heads/#{r["branch"]}" }.sort, shotgun_branches.sort
    sessions.each { |s| assert_equal rev(s[:clone], "HEAD"), rev(@host, s[:record]["branch"]) }
    assert_empty tmp_refs
  end

  def test_delivers_branches_at_the_clone_head
    a = session("20260927-110000-aaaa", commits: 2)
    items, = prepare([a[:record]])
    Shotgun::Deliver.create_branches(@host, items)
    assert_equal rev(a[:clone], "HEAD"), rev(@host, "shotgun/20260927-110000-aaaa")
    assert_empty tmp_refs
  end

  def test_fetch_runs_no_source_config
    s = session("20260927-110000-aaaa", commits: 1)
    clone = s[:clone]
    canary = File.join(@tmp, "canary")
    hook = File.join(@tmp, "poison.sh")
    File.write(hook, "#!/bin/sh\ntouch #{canary}\nexit 0\n")
    File.chmod(0o755, hook)
    hooks_dir = File.join(clone, ".git", "hooks")
    FileUtils.mkdir_p(hooks_dir)
    %w[pre-upload-pack post-upload-pack reference-transaction post-checkout pre-push fsmonitor-watchman].each do |name|
      FileUtils.cp(hook, File.join(hooks_dir, name))
    end
    { "core.fsmonitor" => hook, "uploadpack.packObjectsHook" => hook, "core.hooksPath" => hooks_dir }.each do |k, v|
      system("git", "-C", clone, "config", k, v, exception: true)
    end

    # the canary works: plain git in the clone runs its fsmonitor
    system("git", "-C", clone, "status", "--short", in: File::NULL, out: File::NULL, err: File::NULL)
    assert File.exist?(canary), "canary sanity check"
    FileUtils.rm_f(canary)

    items, = prepare([s[:record]])
    Shotgun::Deliver.create_branches(@host, items)
    assert_equal rev(clone, "HEAD"), rev(@host, "shotgun/20260927-110000-aaaa")
    refute File.exist?(canary), "deliver ran config or hooks from the clone"
  end

  def test_checked_out_branch_unmoved
    s = session("20260927-110000-aaaa", commits: 3)
    before = [File.read(File.join(@host, ".git", "HEAD")), rev(@host, "master")]
    items, = prepare([s[:record]])
    Shotgun::Deliver.create_branches(@host, items)
    assert_equal before, [File.read(File.join(@host, ".git", "HEAD")), rev(@host, "master")]
  end

  def test_output_lines
    item = Shotgun::Deliver::Item.new(record: { "id" => "x" }, commits: 1, subject: "Fix \e[31mit")
    assert_equal "→ delivering agent work from 1 completed session:", Shotgun::Deliver.header(1)
    assert_equal "→ delivering agent work from 2 completed sessions:", Shotgun::Deliver.header(2)
    assert_equal '    shotgun/x  1 commit   "Fix \\e[31mit"', Shotgun::Deliver.line(item, 9)
    assert_equal "  delivered 1 branch to /r", Shotgun::Deliver.footer(1, "/r")
    assert_equal "  delivered 2 branches to /r", Shotgun::Deliver.footer(2, "/r")
  end

  def test_prepare_strips_control_characters_from_the_subject
    s = session("20260927-110000-aaaa", commits: 0)
    commit(s[:clone], "evil \e]0;title\a subject")
    items, = prepare([s[:record]])
    assert_equal "evil ?]0;title? subject", items.first.subject
  end

  private

  # A clone of the host on shotgun/<id> at base with `commits` agent commits,
  # plus the host-side record that points at it.
  def session(id, commits:)
    clone = File.join(@tmp, "vol-#{id}")
    system("git", "clone", "-q", "--no-hardlinks", @host, clone, exception: true)
    system("git", "-C", clone, "switch", "-q", "-c", "shotgun/#{id}", exception: true)
    commits.times { |i| commit(clone, "agent #{i + 1}") }
    record = Shotgun::Session.new_record(@host, id: id, base: @base)
    @volumes[record["volume"]] = clone
    { clone: clone, record: record }
  end

  def prepare(records)
    failures = []
    result = Shotgun::Deliver.prepare(@host, records, mountpoint: ->(v) { @volumes[v] }, wrap: [], failures: failures)
    raise Shotgun::Error, failures.first unless failures.empty?

    result
  end

  def commit(dir, message)
    system(*GIT, "-C", dir, "commit", "-q", "--allow-empty", "-m", message, exception: true)
  end

  def rev(dir, ref)
    IO.popen(["git", "-C", dir, "rev-parse", ref], &:read).strip
  end

  def ref(dir, name)
    out, _err, status = Open3.capture3("git", "-C", dir, "rev-parse", "--verify", "--quiet", name)
    status.success? ? out.strip : nil
  end

  def tmp_refs
    IO.popen(["git", "-C", @host, "for-each-ref", "--format=%(refname)", Shotgun::Deliver::TMP], &:read).split
  end

  def shotgun_branches
    IO.popen(["git", "-C", @host, "for-each-ref", "--format=%(refname)", "refs/heads/shotgun"], &:read).split
  end
end
