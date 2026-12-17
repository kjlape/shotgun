require "shellwords"
require_relative "../test_helper"
require "minitest/mock"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require_relative "../signing_helper"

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
    assert_equal items.map(&:tmp_ns).sort, tmp_namespaces
    assert_equal "shotgun/#{two[:record]["id"]}", items.first.branch
  end

  def test_prepare_treats_a_missing_volume_as_empty
    s = session("20260927-110000-aaaa", commits: 1)
    @volumes.delete(s[:record]["volume"])
    assert_equal [[], [s[:record]]], prepare([s[:record]])
    assert_empty tmp_namespaces
  end

  def test_prepare_holds_back_a_poisoned_clone_and_delivers_the_clean_one
    good = session("20260927-110000-aaaa", commits: 1)
    bad = session("20260927-100000-bbbb", commits: 1)
    File.write(File.join(bad[:clone], ".git", "commondir"), File.join(@host, ".git"))

    held = []
    items, empty = Shotgun::Deliver.prepare(@host, [good[:record], bad[:record]],
                                            mountpoint: ->(v) { @volumes[v] }, wrap: [], failures: [], held: held)
    assert_equal [good[:record]], items.map(&:record)
    assert_empty empty
    assert_equal [[bad[:record], :inspection_error]], held.map { |p| [p.record, p.kind] }
    assert_match(/commondir/, held.first.detail)
    assert_equal items.map(&:tmp_ns), tmp_namespaces, "only the clean session was fetched"
  end

  def test_prepare_holds_back_dirty_sessions_and_fetches_only_clean_ones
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

    fetched = []
    real = Shotgun::Deliver.method(:fetch)
    held = []
    items, empties = Shotgun::Deliver.stub(:fetch, ->(repo, clone, tmp, wrap) { fetched << clone; real.call(repo, clone, tmp, wrap) }) do
      Shotgun::Deliver.prepare(@host, records, mountpoint: mountpoint, wrap: [], failures: [], held: held)
    end
    assert_equal [clean[:record]], items.map(&:record)
    assert_equal [empty[:record], gone[:record]], empties
    assert_equal [[dirty[:record], :dirty, nil], [dirty_none[:record], :dirty, nil]],
                 held.map { |p| [p.record, p.kind, p.detail] }
    assert_equal [clean[:clone], empty[:clone]], fetched, "dirty clones are never fetched"
    assert_equal [1] * 5, records.map { |r| lookups[r["volume"]] }, "each volume is looked up once"
    assert_equal before, records, "no record is changed"
    assert_equal items.map(&:tmp_ns), tmp_namespaces
    assert_empty shotgun_branches
  end

  def test_prepare_reports_every_independent_problem_in_record_order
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
    held = []
    items, = Shotgun::WorkspaceStatus.stub(:dirty?, ->(c, **kw) { inspected << c; real.call(c, **kw) }) do
      Shotgun::Deliver.prepare(@host, [unsafe, corrupt, lookup, dirty, clean].map { |s| s[:record] },
                               mountpoint: mountpoint, wrap: [], failures: [], held: held)
    end
    assert_equal [clean[:record]], items.map(&:record)
    assert_equal [[unsafe, :inspection_error], [corrupt, :inspection_error], [lookup, :inspection_error], [dirty, :dirty]]
                   .map { |s, kind| [s[:record], kind] },
                 held.map { |p| [p.record, p.kind] }
    details = held.map(&:detail)
    assert_match(/commondir redirect/, details[0])
    assert_match(/cannot check the workspace for uncommitted changes/, details[1])
    assert_match(/boom/, details[2])
    assert_nil details[3]
    details.compact.each { |d| refute_match(/session 2026/, d, "the session id is added once, when rendered") }
    assert_equal [corrupt, dirty, clean].map { |s| s[:clone] }, inspected, "an unsafe clone is never inspected"
    assert_equal items.map(&:tmp_ns), tmp_namespaces
  end

  def test_prepare_without_a_held_collector_raises_instead_of_dropping_a_session
    dirty = session("20260927-110000-aaaa", commits: 1)
    File.write(File.join(dirty[:clone], "a.txt"), "x")
    err = assert_raises(Shotgun::Error) { prepare([dirty[:record]]) }
    assert_match(/session 20260927-110000-aaaa: has uncommitted changes; held back/, err.message)
    assert_empty tmp_namespaces
  end

  def test_prepare_holds_back_an_existing_mountpoint_without_a_clone
    s = session("20260927-110000-aaaa", commits: 1)
    FileUtils.rm_rf(File.join(s[:clone], ".git"))
    held = []
    items, empty = Shotgun::Deliver.prepare(@host, [s[:record]], mountpoint: ->(v) { @volumes[v] }, wrap: [], failures: [], held: held)
    assert_empty items
    assert_empty empty
    assert_equal [:inspection_error], held.map(&:kind)
    assert_match(/is missing/, held.first.detail)
  end

  def test_held_back_lines
    rec = ->(id) { { "id" => id } }
    dirty = Shotgun::Deliver::Problem.new(record: rec["a1"], kind: :dirty)
    dirty2 = Shotgun::Deliver::Problem.new(record: rec["b2"], kind: :dirty)
    error = Shotgun::Deliver::Problem.new(record: rec["c\e[2J3"], kind: :inspection_error,
                                          detail: "git status failed: \e]0;pwned\a bad\nindex\n")
    summary = "shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them."

    assert_empty Shotgun::Deliver.held_back_lines([])
    fallback = "shotgun:   no way to look at it from here is available"
    assert_equal [
      "shotgun: warning: session a1 has uncommitted changes; held back, not delivered.",
      fallback,
      "shotgun: warning: session b2 has uncommitted changes; held back, not delivered.",
      fallback,
      summary
    ], Shotgun::Deliver.held_back_lines([dirty, dirty2])

    lines = Shotgun::Deliver.held_back_lines([error])
    assert_equal ["shotgun: session c?[2J3: cannot inspect workspace: git status failed: ?]0;pwned? bad?index; held back, not delivered.",
                  fallback, summary], lines
    lines.each { |l| refute_match(/[[:cntrl:]]/, l) }
    refute(lines.any? { |l| l.include?("warning") }, "an inspection failure is not a finding of uncommitted work")

    mixed = Shotgun::Deliver.held_back_lines([error, dirty])
    assert_equal [lines.first, fallback, Shotgun::Deliver.held_back_lines([dirty]).first, fallback, summary], mixed
  end

  def test_held_back_lines_offer_a_quoted_unshare_peek_and_never_git
    mp = "/vol/it's a \"dir\"/_data\e[2J"
    problem = Shotgun::Deliver::Problem.new(record: { "id" => "a1" }, kind: :dirty, mountpoint: mp)
    lines = Shotgun::Deliver.held_back_lines([problem])
    safe = "/vol/it's a \"dir\"/_data?[2J"
    assert_includes lines, "shotgun:   to look at it: podman unshare ls -lAb -- #{Shellwords.escape(safe)}"
    refute(lines.any? { |l| l.include?("cat") }, "cat would print agent bytes raw and follow symlinks")
    lines.each { |l| refute_match(/[[:cntrl:]]|\bgit\b/, l) }
    assert_equal ["podman", "unshare", "ls", "-lAb", "--", safe],
                 Shellwords.split(lines.grep(/ls -lAb/).first.sub(/\A.*look at it: /, ""))
    refute(lines.any? { |l| l.include?("no way to look") })
  end

  def test_the_same_lookup_failure_for_every_session_collapses_to_one_line
    lookup = lambda { |id, vol, why|
      Shotgun::Deliver::Problem.new(record: { "id" => id, "volume" => vol }, kind: :inspection_error, detail: why)
    }
    summary = "shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them."
    same = [lookup["a1", "vol-a", "podman is not installed"], lookup["b2", "vol-b", "podman is not installed"]]
    assert_equal ["shotgun: cannot inspect 2 sessions (a1, b2): podman is not installed; held back, not delivered.", summary],
                 Shotgun::Deliver.held_back_lines(same)

    by_volume = [lookup["a1", "vol-a", "podman volume inspect vol-a failed: boom"],
                 lookup["b2", "vol-b", "podman volume inspect vol-b failed: boom"]]
    assert_equal ["shotgun: cannot inspect 2 sessions (a1, b2): podman volume inspect <volume> failed: boom; held back, not delivered.", summary],
                 Shotgun::Deliver.held_back_lines(by_volume)

    differ = [lookup["a1", "vol-a", "podman is not installed"], lookup["b2", "vol-b", "other"]]
    assert_equal 5, Shotgun::Deliver.held_back_lines(differ).size
    assert_equal 3, Shotgun::Deliver.held_back_lines([same.first]).size
  end

  def test_prepare_holds_back_a_session_whose_inspection_raises_an_unexpected_error
    broken = session("20260927-140000-aaaa", commits: 1)
    corrupt = session("20260927-130000-bbbb", commits: 1)
    corrupt[:record].delete("volume")
    clean = session("20260927-120000-cccc", commits: 1)
    wrap_for = ->(c) { c == broken[:clone] ? ["/nonexistent/wrapper"] : [] }
    held = []
    real = Shotgun::Deliver.method(:check_clone)
    items, = Shotgun::Deliver.stub(:check_clone, ->(c, wrap:) { real.call(c, wrap: wrap_for.call(c)) }) do
      Shotgun::Deliver.prepare(@host, [broken, corrupt, clean].map { |s| s[:record] },
                               mountpoint: ->(v) { @volumes[v] }, wrap: [], failures: [], held: held)
    end
    assert_equal [clean[:record]], items.map(&:record)
    assert_equal [broken[:record], corrupt[:record]], held.map(&:record)
    assert_equal %i[inspection_error inspection_error], held.map(&:kind)
    assert_match(/ENOENT/, held[0].detail)
    assert_match(/KeyError/, held[1].detail)
    assert_equal items.map(&:tmp_ns), tmp_namespaces
  end

  def test_held_back_lines_collapse_prefix_overlapping_volume_names_by_identity
    lookup = lambda { |id, vol, why|
      Shotgun::Deliver::Problem.new(record: { "id" => id, "volume" => vol }, kind: :inspection_error, detail: why)
    }
    summary = "shotgun: held-back sessions keep their storage; rerun shotgun deliver after you resolve them."
    short = lookup["a1", "vol-a", "podman volume inspect vol-a failed: boom"]
    long = lookup["b2", "vol-ab", "podman volume inspect vol-ab failed: boom"]
    assert_equal ["shotgun: cannot inspect 2 sessions (a1, b2): podman volume inspect <volume> failed: boom; held back, not delivered.", summary],
                 Shotgun::Deliver.held_back_lines([short, long])
    assert_equal ["shotgun: cannot inspect 2 sessions (b2, a1): podman volume inspect <volume> failed: boom; held back, not delivered.", summary],
                 Shotgun::Deliver.held_back_lines([long, short])

    # a volume name that is a prefix of podman's own words is replaced only as a whole token
    a = lookup["a1", "fail", "podman volume inspect fail failed: boom"]
    b = lookup["b2", "failed-2", "podman volume inspect failed-2 failed: boom"]
    assert_equal ["shotgun: cannot inspect 2 sessions (a1, b2): podman volume inspect <volume> failed: boom; held back, not delivered.", summary],
                 Shotgun::Deliver.held_back_lines([a, b])
  end

  def test_a_held_back_record_is_kept_by_clean
    dirty = session("20260927-110000-aaaa", commits: 1)
    File.write(File.join(dirty[:clone], "a.txt"), "x")
    held = []
    Shotgun::Deliver.prepare(@host, [dirty[:record]], mountpoint: ->(v) { @volumes[v] }, wrap: [], failures: [], held: held)
    entries = held.map { |h| Shotgun::Clean::Entry.new(record: h.record, dir: @tmp, exit: nil, state: "ended") }
    plan = Shotgun::Clean.plan(entries, all: false, workspace: Shotgun::Backend::Podman.method(:workspace_handle),
                                        volume_exists: ->(_) { true }, network_exists: ->(_) { false })
    assert_equal [[dirty[:record]["volume"], "undelivered"]], plan.kept.map { |k| [k.target, k.reason] }
    assert_empty plan.actions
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
    assert_empty tmp_namespaces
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
                  "refs/shotgun-deliver/20260927-100000-cccc-#{Process.pid}"].sort, tmp_namespaces.sort
  end

  def bad_base(session)
    bad = session[:record].dup
    bad.define_singleton_method(:[]) { |k| (k == "base") ? raise(ArgumentError, "boom") : super(k) }
    bad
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
    assert_equal items.map(&:tmp_ns).sort, tmp_namespaces.sort
  end

  # The two isolation modes together: an unexpected error on one record is a
  # failure line, a dirty one is held back, and the clean ones still prepare.
  def test_prepare_isolates_an_unexpected_error_and_holds_back_a_dirty_session
    a = session("20260927-120000-aaaa", commits: 1)
    b = session("20260927-110000-bbbb", commits: 1)
    dirty = session("20260927-100000-cccc", commits: 1)
    c = session("20260927-090000-dddd", commits: 1)
    File.write(File.join(dirty[:clone], "wip.txt"), "x")
    failures = []
    held = []
    items, empty = Shotgun::Deliver.prepare(@host, [a[:record], bad_base(b), dirty[:record], c[:record]],
                                            mountpoint: ->(v) { @volumes[v] }, wrap: [],
                                            failures: failures, held: held)
    assert_equal %w[shotgun/20260927-120000-aaaa shotgun/20260927-090000-dddd], items.map(&:branch)
    assert_empty empty
    assert_equal ["session 20260927-110000-bbbb: ArgumentError: boom"], failures
    assert_equal [[dirty[:record], :dirty]], held.map { |p| [p.record, p.kind] }
    assert_equal items.map(&:tmp_ns).sort, tmp_namespaces.sort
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
    assert_empty tmp_namespaces
  end

  def test_create_branches_removes_unlanded_temp_refs_even_when_block_raises
    a = session("20260927-110000-aaaa", commits: 1)
    b = session("20260927-100000-bbbb", commits: 1)
    items, = prepare([a[:record], b[:record]])
    assert_raises(RuntimeError) { Shotgun::Deliver.create_branches(@host, items.reverse) { raise "boom" } }
    assert_empty tmp_namespaces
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
    assert_empty tmp_namespaces

    # a branch already at <sha> (a concurrent deliver won) counts as delivered
    yielded.clear
    system("git", "-C", @host, "update-ref", "-d", "refs/heads/shotgun/20260927-100000-bbbb", exception: true)
    items, = prepare([b[:record]])
    system("git", "-C", @host, "update-ref", "refs/heads/shotgun/20260927-100000-bbbb", items.first.sha, exception: true)
    Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i }
    assert_equal items, yielded
    assert_empty tmp_namespaces
  end

  # A caller block that raises (the record write) aborts the batch; no temp ref
  # may survive, whatever the error class.
  [Shotgun::Error.new("boom"), Errno::ENOSPC.new].each do |error|
    define_method("test_raising_block_leaves_no_temp_refs_#{error.class.name.gsub("::", "_").downcase}") do
      a = session("20260927-110000-aaaa", commits: 1)
      b = session("20260927-100000-bbbb", commits: 1)
      items, = prepare([a[:record], b[:record]])
      assert_equal 2, tmp_namespaces.size
      assert_raises(error.class) { Shotgun::Deliver.create_branches(@host, items) { |_i| raise error } }
      assert_empty tmp_namespaces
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
    assert_empty tmp_namespaces
  end

  def test_delivers_branches_at_the_clone_head
    a = session("20260927-110000-aaaa", commits: 2)
    items, = prepare([a[:record]])
    Shotgun::Deliver.create_branches(@host, items)
    assert_equal rev(a[:clone], "HEAD"), rev(@host, "shotgun/20260927-110000-aaaa")
    assert_empty tmp_namespaces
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

  # --- other branches the agent left behind ---------------------------------

  def test_prepare_keeps_a_branch_the_agent_switched_away_from
    s = session("20260927-110000-aaaa", commits: 1)
    branch_with(s[:clone], "experiment", commits: 2)

    items, empty = prepare([s[:record]])
    assert_empty empty
    assert_equal 1, items.first.commits
    assert_equal [["experiment", rev(s[:clone], "experiment"), 2]],
                 items.first.extras.map { |e| [e.name, e.sha, e.commits] }
    assert_equal "shotgun/20260927-110000-aaaa-experiment", items.first.extras.first.branch("20260927-110000-aaaa")
  end

  def test_branches_covered_by_head_or_base_are_not_kept
    system(*GIT, "-C", @host, "commit", "-q", "--allow-empty", "-m", "second", exception: true)
    @base = rev(@host, "HEAD")
    s = session("20260927-110000-aaaa", commits: 2)
    git_in(s[:clone], "branch", "in-head", "HEAD~1")      # contained in HEAD
    git_in(s[:clone], "branch", "at-tip", "HEAD")         # HEAD's own tip
    git_in(s[:clone], "branch", "at-base", @base)         # at base
    git_in(s[:clone], "branch", "under-base", "#{@base}~1") # contained in base

    items, = prepare([s[:record]])
    assert_equal [], items.first.extras
  end

  def test_prepare_counts_covered_branches_whose_tip_moved_off_the_base
    id = "20260927-110000-aaaa"
    s = session(id, commits: 2)
    branch_with(s[:clone], "experiment", commits: 2)
    git_in(s[:clone], "branch", "merged-already", "HEAD~1") # moved, every commit on HEAD

    items, = prepare([s[:record]])
    assert_equal 1, items.first.skipped
    assert_equal ["experiment"], items.first.extras.map(&:name)
  end

  def test_prepare_counts_neither_the_base_copy_nor_the_head_branch
    s = session("20260927-110000-aaaa", commits: 1)
    git_in(s[:clone], "branch", "at-base", @base)
    git_in(s[:clone], "branch", "under-base", "#{@base}~0") # same tip as the copied master

    items, = prepare([s[:record]])
    assert_equal 0, items.first.skipped # master, at-base, under-base all sit at base; HEAD is the review branch
  end

  def test_a_branch_at_the_head_tip_is_not_counted_as_skipped
    s = session("20260927-110000-aaaa", commits: 2)
    git_in(s[:clone], "branch", "twin", "HEAD")

    items, = prepare([s[:record]])
    assert_equal 0, items.first.skipped
  end

  def test_skipped_line_text
    mk = ->(n) { Shotgun::Deliver::Item.new(record: { "id" => "x" }, skipped: n) }
    assert_equal "      skipped 1 branch already on shotgun/x or the base", Shotgun::Deliver.skipped_line(mk.call(1))
    assert_equal "      skipped 2 branches already on shotgun/x or the base", Shotgun::Deliver.skipped_line(mk.call(2))
    assert_nil Shotgun::Deliver.skipped_line(mk.call(0))
    assert_nil Shotgun::Deliver.skipped_line(mk.call(nil))
  end

  def test_a_detached_head_keeps_every_named_branch_with_new_commits
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    branch_with(s[:clone], "named", commits: 1)
    git_in(s[:clone], "switch", "-q", "--detach", "shotgun/#{id}")
    commit(s[:clone], "detached work")

    items, = prepare([s[:record]])
    assert_equal rev(s[:clone], "HEAD"), items.first.sha
    assert_equal ["named"], items.first.extras.map(&:name)
  end

  def test_the_clones_own_branch_left_behind_is_kept_under_the_literal_name
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    git_in(s[:clone], "switch", "-q", "-c", "experiment", "master")
    commit(s[:clone], "other work")

    items, = prepare([s[:record]])
    assert_equal rev(s[:clone], "experiment"), items.first.sha
    assert_equal ["shotgun/#{id}"], items.first.extras.map(&:name)
    assert_equal "shotgun/#{id}-shotgun/#{id}", items.first.extras.first.branch(id)

    Shotgun::Deliver.create_branches(@host, items)
    assert_equal rev(s[:clone], "shotgun/#{id}"), ref(@host, "refs/heads/shotgun/#{id}-shotgun/#{id}")
    assert_empty tmp_namespaces
  end

  def test_create_branches_lands_the_review_branch_and_every_extra
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    branch_with(s[:clone], "experiment", commits: 2)
    branch_with(s[:clone], "wip", commits: 1)
    before = [File.read(File.join(@host, ".git", "HEAD")), rev(@host, "master")]

    items, = prepare([s[:record]])
    assert_operator tmp_namespaces.size, :==, 1
    yielded = []
    Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i }
    assert_equal items, yielded
    assert_equal rev(s[:clone], "HEAD"), ref(@host, "refs/heads/shotgun/#{id}")
    assert_equal rev(s[:clone], "experiment"), ref(@host, "refs/heads/shotgun/#{id}-experiment")
    assert_equal rev(s[:clone], "wip"), ref(@host, "refs/heads/shotgun/#{id}-wip")
    assert_equal before, [File.read(File.join(@host, ".git", "HEAD")), rev(@host, "master")]
    assert_empty tmp_namespaces
  end

  def test_an_extra_already_at_the_same_sha_counts_as_landed
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    branch_with(s[:clone], "experiment", commits: 2)
    system("git", "-C", @host, "fetch", "-q", s[:clone], "experiment:shotgun/#{id}-experiment", exception: true)

    items, = prepare([s[:record]])
    yielded = []
    Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i }
    assert_equal items, yielded
    assert_empty tmp_namespaces
  end

  def test_prepare_fails_a_session_whose_extra_target_exists_elsewhere
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    branch_with(s[:clone], "experiment", commits: 2)
    system("git", "-C", @host, "branch", "shotgun/#{id}-experiment", @base, exception: true)

    failures = []
    items, empty = Shotgun::Deliver.prepare(@host, [s[:record]], mountpoint: ->(v) { @volumes[v] }, wrap: [], failures: failures)
    assert_empty items
    assert_empty empty
    assert_equal ["session #{id}: shotgun/#{id}-experiment already exists at #{@base[0, 12]}; not moving it"], failures
    assert_equal @base, rev(@host, "shotgun/#{id}-experiment")
    assert_nil ref(@host, "refs/heads/shotgun/#{id}")
    assert_empty tmp_namespaces
  end

  def test_create_branches_holds_a_session_whose_extra_was_planted_elsewhere
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    branch_with(s[:clone], "experiment", commits: 2)
    items, = prepare([s[:record]])
    system("git", "-C", @host, "branch", "shotgun/#{id}-experiment", @base, exception: true)

    yielded = []
    err = assert_raises(Shotgun::Deliver::Failed) { Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i } }
    assert_empty yielded
    assert_equal ["session #{id}: shotgun/#{id}-experiment already exists at #{@base[0, 12]}; not moving it"], err.failures
    assert_equal @base, rev(@host, "shotgun/#{id}-experiment"), "a planted branch is never moved"
    assert_equal rev(s[:clone], "HEAD"), ref(@host, "refs/heads/shotgun/#{id}"), "the review branch that landed stays"
    assert_empty tmp_namespaces

    # the user moves the clashing branch away; a retry lands the rest
    system("git", "-C", @host, "branch", "-D", "-q", "shotgun/#{id}-experiment", exception: true)
    items, = prepare([s[:record]])
    Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i }
    assert_equal items, yielded
    assert_equal rev(s[:clone], "experiment"), ref(@host, "refs/heads/shotgun/#{id}-experiment")
  end

  def test_an_extra_name_git_refuses_fails_the_session
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    branch_with(s[:clone], "experiment", commits: 1)
    items, = prepare([s[:record]])
    # a file/directory clash: shotgun/<id>-experiment can't exist beside it
    system("git", "-C", @host, "branch", "shotgun/#{id}-experiment/x", @base, exception: true)

    err = assert_raises(Shotgun::Deliver::Failed) { Shotgun::Deliver.create_branches(@host, items) }
    assert_equal 1, err.failures.size
    assert_match(/\Asession #{id}: cannot create shotgun\/#{id}-experiment: /, err.failures.first)
    assert_nil ref(@host, "refs/heads/shotgun/#{id}-experiment")
    assert_empty tmp_namespaces
  end

  def test_a_session_with_commits_only_on_other_branches_is_an_item_without_a_review_branch
    id = "20260927-110000-aaaa"
    s = session(id, commits: 0)
    branch_with(s[:clone], "experiment", commits: 2)

    items, empty = prepare([s[:record]])
    assert_empty empty
    assert_equal 1, items.size
    item = items.first
    refute item.review?
    assert_equal 0, item.commits
    assert_equal ["experiment"], item.extras.map(&:name)
    assert_equal [["shotgun/#{id}-experiment", item.extras.first.sha]], item.targets
    assert_equal "    shotgun/#{id}  no commits on the checked-out branch", Shotgun::Deliver.line(item, 12)
    assert_equal 0, Shotgun::Deliver.width([item])

    landed = []
    Shotgun::Deliver.create_branches(@host, items) { |i| landed << i }
    assert_equal [item], landed
    assert_equal item.extras.first.sha, ref(@host, "refs/heads/shotgun/#{id}-experiment")
    assert_nil ref(@host, "refs/heads/shotgun/#{id}")
    assert_empty tmp_namespaces
  end

  def test_a_session_with_no_commits_on_any_branch_is_empty_and_leaves_no_temp_refs
    id = "20260927-110000-aaaa"
    s = session(id, commits: 0)
    git_in(s[:clone], "branch", "untouched")

    items, empty = prepare([s[:record]])
    assert_empty items
    assert_equal [s[:record]], empty
    assert_empty tmp_namespaces
  end

  def test_fetch_reads_every_branch_in_one_vetted_fetch
    s = session("20260927-110000-aaaa", commits: 1)
    poisoned = session("20260927-100000-bbbb", commits: 1)
    File.write(File.join(poisoned[:clone], ".git", "commondir"), File.join(@host, ".git"))
    calls = []
    real = Open3.method(:capture3)
    held = []
    Open3.stub(:capture3, ->(*args, **kw) { calls << args; real.call(*args, **kw) }) do
      Shotgun::Deliver.prepare(@host, [s[:record], poisoned[:record]], mountpoint: ->(v) { @volumes[v] },
                                                                       wrap: [], failures: [], held: held)
    end
    fetches = calls.select { |c| c.include?("fetch") }
    assert_equal 1, fetches.size, "only the clean clone is fetched"
    argv = fetches.first
    ns = "refs/shotgun-deliver/20260927-110000-aaaa-#{Process.pid}"
    assert_equal [File.join(s[:clone], ".git"), "+HEAD:#{ns}/HEAD", "+refs/heads/*:#{ns}/heads/*"], argv.last(3)
    assert_equal "git upload-pack --strict", argv[argv.index("--upload-pack") + 1]
    assert_equal [poisoned[:record]], held.map(&:record)
    # no other host git command names either clone
    git_on_clone = calls.select { |c| c.first == "git" && c.any? { |a| a.to_s.start_with?(s[:clone], poisoned[:clone]) } }
    assert_equal fetches, git_on_clone
  end

  def test_also_kept_line_and_footer_with_extras
    extra = Shotgun::Deliver::Extra.new(name: "experiment", sha: "x", commits: 2)
    assert_equal "      also kept: shotgun/x-experiment  (2 commits)", Shotgun::Deliver.also_kept_line(extra, "x")
    one = Shotgun::Deliver::Extra.new(name: "evil\e]0;t\a", sha: "x", commits: 1)
    assert_equal "      also kept: shotgun/x-evil?]0;t?  (1 commit)", Shotgun::Deliver.also_kept_line(one, "x")
    assert_equal "  delivered 2 branches (1 extra recoverable) to /r", Shotgun::Deliver.footer(2, "/r", extra: 1)
    assert_equal "  delivered 3 branches (2 extra recoverable) to /r", Shotgun::Deliver.footer(3, "/r", extra: 2)
    assert_equal "  delivered 1 branch to /r", Shotgun::Deliver.footer(1, "/r", extra: 0)
  end

  def test_prepare_strips_control_characters_from_the_subject
    s = session("20260927-110000-aaaa", commits: 0)
    commit(s[:clone], "evil \e]0;title\a subject")
    items, = prepare([s[:record]])
    assert_equal "evil ?]0;title? subject", items.first.subject
  end

  def test_signature_label_wordings
    label = ->(n, a, u, o) { Shotgun::Deliver.signature_label(n, {agent: a, unsigned: u, other: o}) }
    assert_equal "3 commits, all signed by agent key", label.(3, 3, 0, 0)
    assert_equal "1 commit, signed by agent key", label.(1, 1, 0, 0)
    assert_equal "2 commits, 1 unsigned", label.(2, 1, 1, 0)
    assert_equal "2 commits, none signed", label.(2, 0, 2, 0)
    assert_equal "4 commits, 1 unsigned, 1 not signed by agent key", label.(4, 2, 1, 1)
    assert_equal "1 commit, unsigned", label.(1, 0, 1, 0)
    assert_equal "1 commit, not signed by agent key", label.(1, 0, 0, 1)
    assert_equal "3 commits, none signed by agent key", label.(3, 0, 0, 3)
    assert_equal "3 commits, 2 not signed by agent key", label.(3, 1, 0, 2)
    assert_equal "1 commit", Shotgun::Deliver.signature_label(1, nil)
    assert_equal "2 commits, signatures not checked (timed out)", Shotgun::Deliver.signature_label(2, [:unchecked, "timed out"])
  end

  def test_signatures_classify_against_the_records_key
    skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
    home = File.join(@tmp, "home1")
    other_home = File.join(@tmp, "home2")
    key = SigningHelper.with_signing_key(home)
    SigningHelper.with_signing_key(other_home)
    signed(home, "a1")
    signed(home, "a2")
    commit(@host, "plain")
    signed(other_home, "stranger")
    signing = key.to_record
    want = {agent: 2, unsigned: 1, other: 1}

    assert_equal want, Shotgun::Deliver.signatures(@host, @base, rev(@host, "HEAD"), signing)
    # the key has since been removed from the store: the record still decides
    FileUtils.rm_rf(Shotgun::Signing.dir(home))
    assert_equal want, Shotgun::Deliver.signatures(@host, @base, rev(@host, "HEAD"), signing)
    # host config naming another allowed-signers file can't sway it
    File.write(File.join(@tmp, "other-signers"), "")
    gitconfig = File.join(@tmp, "gitconfig")
    File.write(gitconfig, "[gpg \"ssh\"]\n\tallowedSignersFile = #{File.join(@tmp, "other-signers")}\n")
    ENV["GIT_CONFIG_GLOBAL"], old = gitconfig, ENV["GIT_CONFIG_GLOBAL"]
    begin
      assert_equal want, Shotgun::Deliver.signatures(@host, @base, rev(@host, "HEAD"), signing)
    ensure
      ENV["GIT_CONFIG_GLOBAL"] = old
    end
  end

  def test_pgp_armored_signatures_count_as_other_and_never_run_host_gpg
    skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
    key = SigningHelper.with_signing_key(File.join(@tmp, "home1"))
    marker = File.join(@tmp, "gpg-ran")
    fake = File.join(@tmp, "fake-gpg")
    File.write(fake, "#!/bin/sh\ntouch #{marker}\nexit 0\n")
    File.chmod(0o755, fake)
    gitconfig = File.join(@tmp, "gitconfig")
    File.write(gitconfig, "[gpg]\n\tprogram = #{fake}\n[gpg \"x509\"]\n\tprogram = #{fake}\n")
    armor = "-----BEGIN PGP SIGNATURE-----\n\niQEzBAABCAAdFiEEfake\n=abcd\n-----END PGP SIGNATURE-----"
    tree = rev(@host, "HEAD^{tree}")
    parent = rev(@host, "HEAD")
    raw = "tree #{tree}\nparent #{parent}\nauthor A <a@x> 1 +0000\ncommitter A <a@x> 1 +0000\n" \
          "gpgsig #{armor.lines.map(&:chomp).join("\n ")}\n\nforged\n"
    sha = IO.popen(["git", "-C", @host, "hash-object", "-t", "commit", "-w", "--stdin", "--literally"], "r+") { |io| io.write(raw); io.close_write; io.read.strip }
    ENV["GIT_CONFIG_GLOBAL"], old = gitconfig, ENV["GIT_CONFIG_GLOBAL"]
    begin
      assert_equal({agent: 0, unsigned: 0, other: 1}, Shotgun::Deliver.signatures(@host, @base, sha, key.to_record))
    ensure
      ENV["GIT_CONFIG_GLOBAL"] = old
    end
    refute File.exist?(marker), "host gpg ran on an agent-written signature"
  end

  def test_signatures_are_unchecked_with_a_reason_when_the_host_cannot_verify
    skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
    key = SigningHelper.with_signing_key(File.join(@tmp, "home1"))
    commit(@host, "plain")
    head = rev(@host, "HEAD")
    record = key.to_record
    check = ->(want, *args, **kw) { assert_equal [:unchecked, want], Shotgun::Deliver.signatures(@host, @base, *args, **kw) }

    check.("ssh-keygen not found", head, record, keygen: "/nonexistent")
    check.("key has control characters", head, record.merge("public_key" => "x\ny"))
    check.("no key recorded", head, record.merge("public_key" => nil))
    check.("no key recorded", head, record.merge("fingerprint" => 5))
    verdict = Shotgun::Deliver.signatures(@host, @base, "0" * 40, record)
    assert_equal :unchecked, verdict[0]
    assert_match(/\Agit log failed \(.{1,80}\)\z/, verdict[1])
  end

  def test_git_failure_reason_is_sanitized_and_capped
    reason = Shotgun::Deliver.git_failure_reason("fatal: bad \e[31mobject\n" + "x" * 500)
    assert_equal "git log failed (fatal: bad ?[31mobject)", reason
    assert_equal "git log failed", Shotgun::Deliver.git_failure_reason("")
    assert_operator Shotgun::Deliver.git_failure_reason("y" * 500).length, :<=, "git log failed ()".length + 80
  end

  def test_signatures_report_an_io_error_as_unchecked
    skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
    key = SigningHelper.with_signing_key(File.join(@tmp, "home1"))
    boom = ->(*) { raise Errno::EIO }
    Shotgun::Deliver.stub(:capture_bounded, boom) do
      assert_equal [:unchecked, "i/o error (EIO)"], Shotgun::Deliver.signatures(@host, @base, "HEAD", key.to_record)
    end
  end

  def test_a_slow_signature_check_times_out_and_leaves_no_process_behind
    skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
    home = File.join(@tmp, "home1")
    key = SigningHelper.with_signing_key(home)
    signed(home, "a1")
    pidfile = File.join(@tmp, "keygen.pid")
    slow = File.join(@tmp, "slow-keygen")
    File.write(slow, "#!/bin/sh\necho $$ > #{pidfile}\nsleep 30\n")
    File.chmod(0o755, slow)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    verdict = Shotgun::Deliver.signatures(@host, @base, rev(@host, "HEAD"), key.to_record, keygen: slow, timeout: 1)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    assert_equal [:unchecked, "timed out"], verdict
    pid = Integer(File.read(pidfile).strip)
    gone = 50.times.any? do
      Process.kill(0, pid)
      sleep 0.1
      false
    rescue Errno::ESRCH
      true
    end
    assert gone, "the verifier child outlived the timeout"
  end

  def test_the_signature_timeout_is_sixty_seconds
    assert_equal 60, Shotgun::Deliver::SIGNATURE_TIMEOUT
  end

  def test_prepare_and_delivered_record_carry_the_verdict
    skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
    key = SigningHelper.with_signing_key(File.join(@tmp, "home1"))
    s = session("20260927-110000-aaaa", commits: 1)
    plain = session("20260927-100000-bbbb", commits: 1)
    s[:record]["signing"] = key.to_record
    items, = prepare([s[:record], plain[:record]])
    signed_item, plain_item = items
    assert_equal({agent: 0, unsigned: 1, other: 0}, signed_item.signatures)
    assert_nil plain_item.signatures
    assert_equal "    #{signed_item.branch}  1 commit, unsigned  \"agent 1\"", Shotgun::Deliver.line(signed_item, Shotgun::Deliver.width([signed_item]))
    assert_equal({"agent" => 0, "unsigned" => 1, "other" => 0}, Shotgun::Deliver.delivered_record(signed_item)["signatures"])
    refute Shotgun::Deliver.delivered_record(plain_item).key?("signatures")
  end

  # --- signatures on the other branches ---------------------------------------

  # Each extra is checked on its own uncovered commits (tip ^review ^base),
  # on the host, and its also-kept row carries the review row's wording.
  def test_a_signing_session_checks_each_extras_uncovered_commits
    skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
    home = File.join(@tmp, "home1")
    key = SigningHelper.with_signing_key(home)
    id = "20260927-110000-aaaa"
    s = session(id, commits: 0)
    signed_in(s[:clone], home, "review work")
    git_in(s[:clone], "switch", "-q", "-c", "experiment")
    signed_in(s[:clone], home, "try one")
    commit(s[:clone], "try two")
    git_in(s[:clone], "switch", "-q", "shotgun/#{id}")
    branch_with(s[:clone], "all-signed", commits: 0)
    git_in(s[:clone], "switch", "-q", "all-signed")
    signed_in(s[:clone], home, "signed only")
    git_in(s[:clone], "switch", "-q", "shotgun/#{id}")
    s[:record]["signing"] = key.to_record

    item = prepare([s[:record]]).first.first
    assert_equal({agent: 1, unsigned: 0, other: 0}, item.signatures)
    by_name = item.extras.to_h { |e| [e.name, e.signatures] }
    assert_equal({"all-signed" => {agent: 1, unsigned: 0, other: 0},
                  "experiment" => {agent: 1, unsigned: 1, other: 0}}, by_name)
    assert_equal ["      also kept: shotgun/#{id}-all-signed  (1 commit, signed by agent key)",
                  "      also kept: shotgun/#{id}-experiment  (2 commits, 1 unsigned)"],
                 item.extras.map { |e| Shotgun::Deliver.also_kept_line(e, id) }
  end

  # The 60s bound is per session: the review check and every extra's check
  # draw on one budget, so an agent can't multiply it by making branches.
  def test_the_review_and_extra_checks_share_one_session_timeout
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    branch_with(s[:clone], "a", commits: 1)
    branch_with(s[:clone], "b", commits: 1)
    s[:record]["signing"] = {"public_key" => "k", "fingerprint" => "f"}
    timeouts = []
    spy = lambda do |*_args, timeout:, **_kw|
      timeouts << timeout
      sleep 0.05
      [:unchecked, "timed out"]
    end
    Shotgun::Deliver.stub(:signatures, spy) { prepare([s[:record]]) }
    assert_equal 3, timeouts.size
    assert_operator timeouts.first, :<=, Shotgun::Deliver::SIGNATURE_TIMEOUT
    timeouts.each_cons(2) { |a, b| assert_operator b, :<, a }
    assert_operator timeouts.last, :<=, Shotgun::Deliver::SIGNATURE_TIMEOUT - 0.1
  end

  def test_without_a_review_branch_each_extra_still_gets_its_verdict
    skip "ssh-keygen not on PATH" unless SigningHelper.ssh_keygen?
    home = File.join(@tmp, "home1")
    key = SigningHelper.with_signing_key(home)
    id = "20260927-110000-aaaa"
    s = session(id, commits: 0)
    git_in(s[:clone], "switch", "-q", "-c", "experiment")
    signed_in(s[:clone], home, "try one")
    git_in(s[:clone], "switch", "-q", "shotgun/#{id}")
    s[:record]["signing"] = key.to_record

    item = prepare([s[:record]]).first.first
    refute item.review?
    assert_nil item.signatures
    assert_equal "      also kept: shotgun/#{id}-experiment  (1 commit, signed by agent key)",
                 Shotgun::Deliver.also_kept_line(item.extras.first, id)
  end

  def test_extras_of_an_unsigned_session_carry_no_verdict
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    branch_with(s[:clone], "experiment", commits: 1)
    item = prepare([s[:record]]).first.first
    assert_nil item.extras.first.signatures
    assert_equal "      also kept: shotgun/#{id}-experiment  (1 commit)", Shotgun::Deliver.also_kept_line(item.extras.first, id)
  end

  def test_also_kept_line_with_an_unchecked_verdict
    extra = Shotgun::Deliver::Extra.new(name: "experiment", sha: "x", commits: 2, signatures: [:unchecked, "timed out"])
    assert_equal "      also kept: shotgun/x-experiment  (2 commits, signatures not checked (timed out))", Shotgun::Deliver.also_kept_line(extra, "x")
  end

  # --- a clone with a broken branch ref ---------------------------------------

  # One unreadable branch ref makes upload-pack refuse the all-branches fetch
  # ("not our ref 0000…"); HEAD alone still reads, so the review branch lands
  # and the item says its other branches weren't read.
  def test_a_broken_branch_ref_falls_back_to_a_head_only_fetch
    id = "20260927-110000-aaaa"
    s = session(id, commits: 1)
    branch_with(s[:clone], "experiment", commits: 1)
    File.write(File.join(s[:clone], ".git", "refs", "heads", "bad"), "zzzz\n")
    calls = []
    real = Open3.method(:capture3)
    items = nil
    Open3.stub(:capture3, ->(*args, **kw) { calls << args; real.call(*args, **kw) }) do
      items, empty = prepare([s[:record]])
      assert_empty empty
    end
    fetches = calls.select { |c| c.include?("fetch") }
    ns = "refs/shotgun-deliver/#{id}-#{Process.pid}"
    assert_equal 2, fetches.size
    assert_equal [File.join(s[:clone], ".git"), "+HEAD:#{ns}/HEAD"], fetches.last.last(2)
    assert_equal "git upload-pack --strict", fetches.last[fetches.last.index("--upload-pack") + 1]
    assert_includes fetches.last, "transfer.fsckObjects=true"

    item = items.first
    assert item.branches_unread
    assert_equal rev(s[:clone], "HEAD"), item.sha
    assert_equal [], item.extras
    assert_equal 0, item.skipped
    assert_equal [["shotgun/#{id}", item.sha]], item.targets
    assert_equal "      other branches could not be read; session left undelivered", Shotgun::Deliver.unread_line(item)

    yielded = []
    Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i }
    assert_equal items, yielded
    assert_equal rev(s[:clone], "HEAD"), ref(@host, "refs/heads/shotgun/#{id}")
    assert_empty tmp_namespaces

    # a retry finds the review branch already there at the same SHA: landed again
    items, = prepare([s[:record]])
    yielded = []
    Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i }
    assert_equal items, yielded
    assert items.first.branches_unread
    assert_empty tmp_namespaces
  end

  def test_a_broken_branch_ref_with_nothing_on_head_is_an_item_that_lands_nothing
    id = "20260927-110000-aaaa"
    s = session(id, commits: 0)
    branch_with(s[:clone], "experiment", commits: 1)
    File.write(File.join(s[:clone], ".git", "refs", "heads", "bad"), "zzzz\n")

    items, empty = prepare([s[:record]])
    assert_empty empty, "unread branches may hold work: never taken for an empty session"
    item = items.first
    refute item.review?
    assert item.branches_unread
    assert_equal [], item.targets
    yielded = []
    Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i }
    assert_equal items, yielded
    assert_empty shotgun_branches
    assert_empty tmp_namespaces
  end

  def test_unread_line_is_nil_when_every_branch_was_read
    assert_nil Shotgun::Deliver.unread_line(Shotgun::Deliver::Item.new(record: { "id" => "x" }))
    assert_equal "session x\e: other branches could not be read; left undelivered".sub("\e", "?"),
                 Shotgun::Deliver.unread_failure(Shotgun::Deliver::Item.new(record: { "id" => "x\e" }))
  end

  def test_delivered_record_stores_the_unchecked_reason
    item = Shotgun::Deliver::Item.new(record: Shotgun::Session.new_record(@host, id: "20260927-110000-cccc", base: @base),
                                      commits: 1, signatures: [:unchecked, "ssh-keygen not found"])
    record = Shotgun::Deliver.delivered_record(item)
    assert_equal({"unchecked" => "ssh-keygen not found"}, record["signatures"])
    assert_equal "1 commit, signatures not checked (ssh-keygen not found)", Shotgun::Deliver.signature_label(1, item.signatures)
  end

  private

  # A clone of the host on shotgun/<id> at base with `commits` agent commits,
  # plus the host-side record that points at it.
  def signed(home, message)
    system(*GIT, "-C", @host, "-c", "gpg.format=ssh", "-c", "user.signingkey=#{Shotgun::Signing.private_key_path(home)}",
           "commit", "-q", "--allow-empty", "-S", "-m", message, exception: true)
  end

  def signed_in(dir, home, message)
    system(*GIT, "-C", dir, "-c", "gpg.format=ssh", "-c", "user.signingkey=#{Shotgun::Signing.private_key_path(home)}",
           "commit", "-q", "--allow-empty", "-S", "-m", message, exception: true)
  end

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

  # a branch `name` from the clone's current HEAD with `commits` commits, then
  # back to where HEAD was
  def branch_with(clone, name, commits:)
    back = IO.popen(["git", "-C", clone, "symbolic-ref", "--short", "-q", "HEAD"], &:read).strip
    git_in(clone, "switch", "-q", "-c", name)
    commits.times { |i| commit(clone, "#{name} #{i + 1}") }
    git_in(clone, "switch", "-q", back)
  end

  def git_in(dir, *args)
    system("git", "-C", dir, *args, exception: true)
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

  def tmp_namespaces
    IO.popen(["git", "-C", @host, "for-each-ref", "--format=%(refname)", Shotgun::Deliver::TMP], &:read).split.map { |r| r.split("/").first(3).join("/") }.uniq
  end

  def shotgun_branches
    IO.popen(["git", "-C", @host, "for-each-ref", "--format=%(refname)", "refs/heads/shotgun"], &:read).split
  end
end
