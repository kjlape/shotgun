require_relative "../test_helper"
require "minitest/mock"
require "fileutils"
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

    err = assert_raises(Shotgun::Error) { prepare([good[:record], bad[:record]]) }
    assert_match(/session 20260927-100000-bbbb: .*commondir/, err.message)
    assert_empty tmp_refs
    assert_empty shotgun_branches
  end

  def test_prepare_refuses_a_dirty_batch_before_fetching
    clean = session("20260927-110000-aaaa", commits: 1)
    dirty = session("20260927-100000-bbbb", commits: 2)
    File.write(File.join(dirty[:clone], "unfinished.txt"), "x")
    lookups = Hash.new(0)
    mountpoint = ->(v) { lookups[v] += 1; @volumes[v] }

    fetches = 0
    err = Shotgun::Deliver.stub(:fetch, ->(*) { fetches += 1 }) do
      assert_raises(Shotgun::Error) do
        Shotgun::Deliver.prepare(@host, [clean[:record], dirty[:record]], mountpoint: mountpoint, wrap: [])
      end
    end
    assert_match(/\Awarning: session 20260927-100000-bbbb has uncommitted changes; delivery blocked; no sessions were delivered/, err.message)
    assert_match(/Keep session storage/, err.message)
    assert_match(/rerun shotgun deliver/, err.message)
    assert_equal 0, fetches, "nothing is fetched while any session is dirty"
    assert_equal [1, 1], [clean, dirty].map { |s| lookups[s[:record]["volume"]] }
    assert_empty tmp_refs
    assert_empty shotgun_branches
  end

  def test_prepare_refuses_a_dirty_session_without_commits
    s = session("20260927-110000-aaaa", commits: 0)
    File.write(File.join(s[:clone], "README"), "staged")
    system("git", "-C", s[:clone], "add", "README", exception: true)
    gone = session("20260927-100000-bbbb", commits: 0)
    @volumes.delete(gone[:record]["volume"])

    err = assert_raises(Shotgun::Error) { prepare([gone[:record], s[:record]]) }
    assert_match(/session 20260927-110000-aaaa has uncommitted changes/, err.message)
    assert_empty tmp_refs
  end

  def test_prepare_refuses_an_existing_mountpoint_without_a_clone
    s = session("20260927-110000-aaaa", commits: 1)
    FileUtils.rm_rf(File.join(s[:clone], ".git"))
    err = assert_raises(Shotgun::Error) { prepare([s[:record]]) }
    assert_match(/\Asession 20260927-110000-aaaa: .*is missing/, err.message)
  end

  def test_prepare_reports_an_inspection_failure_once_per_session
    s = session("20260927-110000-aaaa", commits: 0)
    File.write(File.join(s[:clone], ".git", "index"), "garbage")
    err = assert_raises(Shotgun::Error) { prepare([s[:record]]) }
    assert_match(/\Asession 20260927-110000-aaaa: cannot check the workspace for uncommitted changes/, err.message)
    assert_equal 1, err.message.scan("session 20260927-110000-aaaa").size
    refute_match(/has uncommitted changes/, err.message)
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
    assert_match(/already exists/, err.message)
    assert_empty yielded
    assert_equal ancestor, rev(@host, "shotgun/20260927-110000-aaaa")
    assert_nil ref(@host, "refs/heads/shotgun/20260927-100000-bbbb")
    assert_empty tmp_refs

    # a branch already at <sha> (a concurrent deliver won) counts as delivered
    items, = prepare([b[:record]])
    system("git", "-C", @host, "update-ref", "refs/heads/shotgun/20260927-100000-bbbb", items.first.sha, exception: true)
    Shotgun::Deliver.create_branches(@host, items) { |i| yielded << i }
    assert_equal items, yielded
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
    Shotgun::Deliver.prepare(@host, records, mountpoint: ->(v) { @volumes[v] }, wrap: [])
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
