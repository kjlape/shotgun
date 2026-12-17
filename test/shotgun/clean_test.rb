require_relative "../test_helper"
require "fileutils"
require "open3"
require "tmpdir"

# Pure planning, times and listing for `shotgun clean`, plus its file
# removals under a tmp HOME. Podman is never called here: states, volume and
# network existence and podman itself are injected.
class Shotgun::CleanTest < Minitest::Test
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def record(id, delivered: false, volume: "vol-#{id}", started: "2026-09-28T10:00:00+00:00")
    {"id" => id, "repo" => "/repo", "volume" => volume, "branch" => "shotgun/#{id}",
     "base" => "a" * 40, "started" => started, "delivered" => delivered}
  end

  def entry(record, state: "ended", exit: nil)
    Shotgun::Clean::Entry.new(record: record, dir: "/s/repo", exit: exit, state: state)
  end

  # clean reaches a session's workspace only through its backend (D11)
  WORKSPACE = Shotgun::Backend::Podman.method(:workspace_handle)

  def plan_of(entries, all: false, exists: ->(_) { true }, networks: ->(_) { false }, state_dir: ->(_) { nil })
    Shotgun::Clean.plan(entries, all: all, workspace: WORKSPACE, volume_exists: exists, network_exists: networks,
                                 state_dir: state_dir)
  end

  def summary(plan)
    {actions: plan.actions.map { |a| [a.kind, a.session_id, a.reason] },
     kept: plan.kept.map { |k| [k.kind, k.session_id, k.reason] }}
  end

  def test_held_sessions_are_left_whole
    plan = plan_of([entry(record("r"), state: "running"), entry(record("s"), state: "starting"),
                    entry(record("u"), state: "unknown")], all: true, networks: ->(_) { true },
                   state_dir: ->(_) { "/dir" })
    assert_equal({actions: [], kept: [["session", "r", "running"], ["session", "s", "starting"], ["session", "u", "unknown"]]},
                 summary(plan))
  end

  def test_the_volume_is_the_backends_workspace_handle
    rec = record("k", delivered: true).merge("backend" => {"name" => "podman", "workspace" => "vol-new"})
    probed = []
    plan = Shotgun::Clean.plan([entry(rec)], all: false, workspace: WORKSPACE,
                                             volume_exists: ->(v) { probed << v },
                                             network_exists: ->(_) { false })
    assert_equal ["vol-new"], probed
    assert_equal "vol-new", plan.actions.first.target
    asked = []
    lookup = lambda do |r|
      asked << r["id"]
      nil # a session with no workspace on its backend
    end
    plan = Shotgun::Clean.plan([entry(record("k", delivered: true))], all: false, workspace: lookup,
                                                                      volume_exists: ->(_) { flunk "no workspace to probe" },
                                                                      network_exists: ->(_) { false })
    assert_equal ["k"], asked
    assert_equal [["record", "k", "ended"]], summary(plan)[:actions]
  end

  def test_a_delivered_volume_and_its_record_go
    plan = plan_of([entry(record("k", delivered: true))])
    assert_equal({actions: [["volume", "k", "delivered"], ["record", "k", "ended"]], kept: []}, summary(plan))
    assert_equal "/s/repo/k.json", plan.actions.last.target
  end

  def test_an_undelivered_volume_keeps_its_record_unless_all
    assert_equal({actions: [], kept: [["volume", "u", "undelivered"]]}, summary(plan_of([entry(record("u"))])))
    assert_equal({actions: [["volume", "u", "undelivered"], ["record", "u", "ended"]], kept: []},
                 summary(plan_of([entry(record("u"))], all: true)))
  end

  def test_a_volume_no_agent_ran_in_goes_without_delivery
    failed = Shotgun::Lifecycle.exit_record(code: 3, reason: "launch_failed")
    assert_equal [["volume", "n", "never_started"], ["record", "n", "ended"]],
                 summary(plan_of([entry(record("n"), exit: failed)]))[:actions]
    ran = Shotgun::Lifecycle.exit_record(code: 3, reason: "launch_failed", container_id: "c0ffee")
    assert_equal [["volume", "n", "undelivered"]], summary(plan_of([entry(record("n"), exit: ran)]))[:kept],
                 "a container existed: something may have run"
    agent = Shotgun::Lifecycle.exit_record(code: 0, reason: "agent_exited")
    assert_equal [["volume", "n", "undelivered"]], summary(plan_of([entry(record("n"), exit: agent)]))[:kept]
  end

  # `shotgun stop` writes the exit record itself when the launcher is gone;
  # it can't know whether a container ran before it got there
  def test_a_stop_written_record_is_never_taken_for_never_started
    gone = Shotgun::Lifecycle.exit_record(code: nil, reason: "stopped", launcher_gone: true)
    assert_equal true, gone["launcher_gone"]
    refute Shotgun::Clean.never_started?(gone)
    assert_equal [["volume", "n", "undelivered"]], summary(plan_of([entry(record("n"), exit: gone)]))[:kept]
    refute Shotgun::Lifecycle.exit_record(code: 143, reason: "stopped").key?("launcher_gone")
  end

  def test_a_gone_volume_leaves_only_its_record_to_prune
    plan = plan_of([entry(record("g"))], exists: ->(_) { false })
    assert_equal({actions: [["record", "g", "ended"]], kept: []}, summary(plan))
  end

  def test_workspace_and_dry_run_records_and_their_leftovers
    workspace = {"id" => "w", "repo" => "/repo", "git" => false, "started" => "2026-09-28T10:00:00+00:00",
                 "egress" => {"network" => "shotgun-egress-1"}}
    dry = workspace.merge("id" => "d", "egress" => {"network" => nil})
    plan = plan_of([entry(workspace), entry(dry, exit: Shotgun::Lifecycle.exit_record(code: 0, reason: "dry_run"))],
                   exists: ->(_) { flunk "a workspace session has no volume" },
                   networks: ->(n) { n == "shotgun-egress-1" }, state_dir: ->(id) { "/state/#{id}" if id == "w" })
    assert_equal [["egress", "w", "ended"], ["state_dir", "w", "ended"], ["record", "w", "ended"],
                  ["record", "d", "dry_run"]], summary(plan)[:actions]
  end

  def test_an_ended_sessions_signing_key_copy_goes_before_its_record
    secrets = {"k" => "shotgun-signing-k", "u" => "shotgun-signing-u"}
    plan = Shotgun::Clean.plan([entry(record("k", delivered: true)), entry(record("u")), entry(record("x"))],
                               all: false, workspace: WORKSPACE, volume_exists: ->(_) { true }, network_exists: ->(_) { false },
                               secret_exists: ->(id) { secrets[id] })
    assert_equal [["volume", "k", "delivered"], ["signing_secret", "k", "ended"], ["record", "k", "ended"],
                  ["signing_secret", "u", "ended"]], summary(plan)[:actions]
    assert_equal "shotgun-signing-k", plan.actions[1].target
    assert_equal [["volume", "u", "undelivered"], ["volume", "x", "undelivered"]], summary(plan)[:kept],
                 "the key copy goes even when the volume stays; x had none"
  end

  def test_a_held_sessions_signing_key_copy_is_kept
    plan = Shotgun::Clean.plan(%w[running starting unknown].map { |st| entry(record(st), state: st) },
                               all: true, workspace: WORKSPACE, volume_exists: ->(_) { true }, network_exists: ->(_) { false },
                               secret_exists: ->(id) { "shotgun-signing-#{id}" })
    assert_empty plan.actions
  end

  def test_orphan_secrets_are_the_ones_no_record_names
    found = Shotgun::Clean.orphan_secrets({"b" => "shotgun-signing-b", "a" => "shotgun-signing-a"}, Set["a"])
    assert_equal [["signing_secret", "shotgun-signing-b", "b", "orphan"]],
                 found.map { |a| [a.kind, a.target, a.session_id, a.reason] }
  end

  def test_signing_key_copies_run_before_records_and_go_through_the_transport
    assert_operator Shotgun::Clean::ORDER.index("signing_secret"), :<, Shotgun::Clean::ORDER.index("record")
    assert_equal "1 signing key copy", Shotgun::Clean.describe([Shotgun::Clean::Action.new(kind: "signing_secret")])
    podman = []
    action = Shotgun::Clean::Action.new(kind: "signing_secret", target: "shotgun-signing-k", session_id: "k")
    failed = Shotgun::Clean.execute([action], podman: ->(args) { podman << args; ["", true] },
                                              runner: ->(_) { flunk }, inspect: ->(_) { flunk })
    assert_equal 0, failed
    assert_equal [%w[secret rm shotgun-signing-k]], podman
    errors = []
    Shotgun::Clean.execute([action], podman: ->(_) { ["Error: busy", false] }, runner: nil, inspect: nil) { |_a, e| errors << e }
    assert_match(/podman secret rm shotgun-signing-k failed: Error: busy/, errors.first)
  end

  def test_listing_names_signing_key_copies
    plan = Shotgun::Clean::Plan.new(actions: [Shotgun::Clean::Action.new(kind: "signing_secret", target: "shotgun-signing-k",
                                                                          session_id: "k", reason: "orphan")], kept: [])
    assert_equal ["", "signing key copies to remove: k"], Shotgun::Clean.listing(plan).drop(1)
  end

  def test_an_ended_sessions_files_go_and_a_held_ones_stay
    plan = Shotgun::Clean.plan([entry(record("u")), entry(record("r"), state: "running")],
                               all: false, workspace: WORKSPACE, volume_exists: ->(_) { true },
                               network_exists: ->(_) { false }, session_files: ->(id) { "/files/#{id}" })
    assert_equal [["session_files", "u", "ended"]], summary(plan)[:actions], "they go even when the volume stays"
    assert_equal "/files/u", plan.actions.first.target
    assert_includes Shotgun::Clean.listing(plan), "session files to remove: u"
    assert_equal "1 session files dir", Shotgun::Clean.describe(plan.actions)
  end

  def test_orphan_state_dirs_and_dangling_index_links
    root = File.join(@tmp, "agent-state")
    FileUtils.mkdir_p(File.join(root, "known-1"))
    FileUtils.mkdir_p(File.join(root, "orphan-1"))
    FileUtils.mkdir_p(File.join(root, ".hidden"))
    File.write(File.join(root, "file-1"), "")
    found = Shotgun::Clean.orphan_state_dirs(root, Set["known-1"])
    assert_equal [["orphan-1", "orphan"]], found.map { |a| [a.session_id, a.reason] }
    assert_equal ["session_files"], Shotgun::Clean.orphan_state_dirs(root, Set["known-1"], kind: "session_files").map(&:kind)
    assert_equal [], Shotgun::Clean.orphan_state_dirs(File.join(@tmp, "none"), Set.new)

    index = File.join(@tmp, "ids")
    FileUtils.mkdir_p(index)
    File.write(File.join(@tmp, "live.json"), "{}")
    File.symlink(File.join(@tmp, "live.json"), File.join(index, "live"))
    File.symlink(File.join(@tmp, "gone.json"), File.join(index, "gone"))
    assert_equal ["gone"], Shotgun::Clean.dangling_index(index).map(&:session_id)
  end

  def test_image_plan_keeps_current_tags_untags_stale_and_duplicate_ones
    images = [
      ["localhost/shotgun-app-aaaaaa:repo", "sha256:1"],   # current
      ["localhost/shotgun-old-bbbbbb:repo", "sha256:1"],   # stale (repo gone)
      ["localhost/shotgun-tmp-cccccc:repo", "sha256:1"],   # unknown, image named by current
      ["localhost/shotgun-x-dddddd:repo", "sha256:2"],     # unknown, only tags of their image:
      ["localhost/shotgun-y-eeeeee:repo", "sha256:2"],     #   the first stays
      ["localhost/shotgun-z-ffffff:repo", "sha256:3"],     # unknown, named by a tag of another name
      ["localhost/probe:latest", "sha256:3"],
      ["localhost/shotgun-agent:latest", "sha256:4"]       # not a per-repo tag: never touched
    ]
    known = {"localhost/shotgun-app-aaaaaa:repo" => :current, "localhost/shotgun-old-bbbbbb:repo" => :stale}
    plan = Shotgun::Clean.image_plan(images, known: known)
    assert_equal [["localhost/shotgun-old-bbbbbb:repo", "stale"], ["localhost/shotgun-tmp-cccccc:repo", "duplicate"],
                  ["localhost/shotgun-y-eeeeee:repo", "duplicate"], ["localhost/shotgun-z-ffffff:repo", "duplicate"]],
                 plan.actions.map { |a| [a.target, a.reason] }
    assert_equal [["localhost/shotgun-app-aaaaaa:repo", "current"], ["localhost/shotgun-x-dddddd:repo", "only_tag"]],
                 plan.kept.map { |a| [a.target, a.reason] }
  end

  def test_known_tags_from_repos
    current = File.join(@tmp, "current")
    plain = File.join(@tmp, "plain")
    broken = File.join(@tmp, "broken")
    FileUtils.mkdir_p([current, plain, broken])
    File.write(File.join(current, ".pi-sandbox"), "containerfile = \"Containerfile\"\n")
    File.write(File.join(broken, ".pi-sandbox"), "not toml [\n")
    gone = File.join(@tmp, "gone")
    known = Shotgun::Clean.known_tags([current, plain, broken, gone])
    assert_equal :current, known[Shotgun::Images.repo_image(current)]
    assert_equal :stale, known[Shotgun::Images.repo_image(plain)]
    assert_equal :current, known[Shotgun::Images.repo_image(broken)], "unreadable config: keep"
    assert_equal :stale, known[Shotgun::Images.repo_image(gone)]
  end

  def test_execute_runs_in_order_and_keeps_a_record_whose_volume_failed
    with_home do |home|
      dir = File.join(home, ".config", "shotgun", "sessions", "shotgun-repo-000000")
      FileUtils.mkdir_p(dir)
      %w[a b].each { |id| File.write(File.join(dir, "#{id}.json"), "{}") }
      act = ->(kind, target, id) { Shotgun::Clean::Action.new(kind: kind, target: target, session_id: id) }
      actions = [act.call("record", File.join(dir, "a.json"), "a"), act.call("record", File.join(dir, "b.json"), "b"),
                 act.call("volume", "vol-a", "a"), act.call("volume", "vol-b", "b"), act.call("image_tag", "t:repo", nil)]
      podman = []
      seen = []
      failed = Shotgun::Clean.execute(actions, podman: ->(args) { podman << args; [true, true] },
                                               runner: ->(argv) { argv.last == "vol-a" ? 1 : 0 },
                                               inspect: ->(_) { ["", "", nil] }) do |action, error|
        seen << [action.kind, action.session_id, error.nil?]
      end
      assert_equal 2, failed
      assert_equal [["volume", "a", false], ["volume", "b", true], ["record", "a", false], ["record", "b", true],
                    ["image_tag", nil, true]], seen
      assert File.exist?(File.join(dir, "a.json")), "a's volume failed: its record stays"
      refute File.exist?(File.join(dir, "b.json"))
      assert_equal [["untag", "t:repo", "t:repo"]], podman, "only that name: a lone image argument untags every name"
    end
  end

  def test_remove_record_takes_its_files_and_own_index_link_only
    with_home do |home|
      root = File.join(home, ".config", "shotgun", "sessions")
      dir = File.join(root, "shotgun-repo-000000")
      FileUtils.mkdir_p([dir, File.join(root, "ids")])
      %w[json exit stop].each { |ext| File.write(File.join(dir, "s1.#{ext}"), "x") }
      File.symlink("../shotgun-repo-000000/s1.json", File.join(root, "ids", "s1"))
      File.write(File.join(root, "other.json"), "x")
      File.symlink("../other.json", File.join(root, "ids", "s2"))
      File.write(File.join(dir, "s2.json"), "x")
      Shotgun::Clean.remove_record(File.join(dir, "s1.json"))
      assert_empty Dir.glob(File.join(dir, "s1.*"))
      refute File.symlink?(File.join(root, "ids", "s1"))
      Shotgun::Clean.remove_record(File.join(dir, "s2.json"))
      assert File.symlink?(File.join(root, "ids", "s2")), "a link to another record is not ours"
      assert_raises(Shotgun::Error) { Shotgun::Clean.remove_record(File.join(home, "elsewhere", "x.json")) }
      assert_raises(Shotgun::Error) { Shotgun::Clean.remove_record(File.join(root, "ids", "s2.json")) }
    end
  end

  def test_remove_state_dir_only_under_the_state_root
    with_home do |home|
      root = File.join(home, Shotgun::Paths::STATE_ROOT)
      FileUtils.mkdir_p(File.join(root, "s1"))
      outside = File.join(home, "keep")
      FileUtils.mkdir_p(outside)
      File.symlink(outside, File.join(root, "s2"))
      Shotgun::Clean.remove_state_dir(File.join(root, "s1"))
      Shotgun::Clean.remove_state_dir(File.join(root, "s2"))
      refute File.exist?(File.join(root, "s1"))
      refute File.symlink?(File.join(root, "s2"))
      assert File.directory?(outside), "a symlink is removed, never followed"
      files = File.join(home, Shotgun::Paths::SESSION_FILES_ROOT, "s1")
      FileUtils.mkdir_p(files)
      Shotgun::Clean.remove_state_dir(files)
      refute File.exist?(files)
      assert_raises(Shotgun::Error) { Shotgun::Clean.remove_state_dir(outside) }
      assert_raises(Shotgun::Error) { Shotgun::Clean.remove_state_dir(File.join(root, "..")) }
    end
  end

  def test_describe_counts_by_kind
    act = ->(kind) { Shotgun::Clean::Action.new(kind: kind) }
    assert_equal "2 volumes, 1 session record, 1 image tag",
                 Shotgun::Clean.describe([act.call("record"), act.call("volume"), act.call("image_tag"), act.call("volume")])
  end

  def test_relative_time_buckets
    now = Time.utc(2026, 9, 28, 12, 0, 0)
    cases = {
      "just now" => "2026-09-28T11:59:40+00:00",
      "1 minute ago" => "2026-09-28T11:59:00+00:00",
      "5 minutes ago" => "2026-09-28T11:55:00+00:00",
      "1 hour ago" => "2026-09-28T11:00:00+00:00",
      "4 hours ago" => "2026-09-28T08:00:00+00:00",
      "1 day ago" => "2026-09-27T11:00:00+00:00",
      "3 days ago" => "2026-09-25T10:00:00+00:00"
    }
    cases.each do |expected, started|
      assert_equal expected, Shotgun::Clean.relative_time(record("x", started: started), now: now)
    end
  end

  def test_listing_sections
    now = Time.utc(2026, 9, 28, 12, 0, 0)
    failed = Shotgun::Lifecycle.exit_record(code: 3, reason: "launch_failed")
    plan = plan_of([entry(record("r", started: "2026-09-28T09:00:00+00:00"), state: "running"),
                    entry(record("s", started: "2026-09-28T09:30:00+00:00"), state: "starting"),
                    entry(record("k", delivered: true, started: "2026-09-28T08:00:00+00:00")),
                    entry(record("n", started: "2026-09-28T08:30:00+00:00"), exit: failed),
                    entry(record("u", started: "2026-09-28T07:00:00+00:00"))])
    plan += Shotgun::Clean::Plan.new(actions: [Shotgun::Clean::Action.new(kind: "image_tag", target: "t:repo", reason: "duplicate")], kept: [])
    assert_equal [
      "2 removable volumes (delivered), 1 undelivered volume, 2 sessions still running",
      "",
      "removable (delivered, not running):",
      "    k  4 hours ago",
      "    n  3 hours ago  never started",
      "",
      "undelivered — kept unless you run clean --all (discarding may lose uncommitted work and undelivered commits):",
      "    u  5 hours ago",
      "",
      "running — never removed:",
      "    r  3 hours ago",
      "    s  2 hours ago  starting",
      "",
      "session records to prune: 2",
      "",
      "image tags to untag (an image stays while another tag names it):",
      "    t:repo  duplicate"
    ], Shotgun::Clean.listing(plan, now: now)
  end

  def test_other_branches_names_what_head_and_the_base_do_not_cover
    base = "a" * 40
    refs = {head: "refs/heads/shotgun/u", branches: {"shotgun/u" => "b" * 40, "master" => base, "zeta" => "c" * 40,
                                                     "experiment" => "d" * 40}}
    assert_equal %w[experiment zeta], Shotgun::Clean.other_branches(refs, base)
    assert_equal %w[experiment master shotgun/u zeta], Shotgun::Clean.other_branches(refs.merge(head: nil), "e" * 40)
  end

  def test_listing_names_other_branches_on_undelivered_rows_in_both_sections
    now = Time.utc(2026, 9, 28, 12, 0, 0)
    probe = ->(rec) { rec["id"] == "u" ? %w[experiment fix-x] : :unreadable }
    kept = Shotgun::Clean.plan([entry(record("u", started: "2026-09-28T07:00:00+00:00")),
                                entry(record("v", started: "2026-09-28T07:00:00+00:00"))],
                               all: false, workspace: WORKSPACE, volume_exists: ->(_) { true },
                               network_exists: ->(_) { false }, branches: probe)
    lines = Shotgun::Clean.listing(kept, now: now)
    assert_includes lines, "    u  5 hours ago  other branches: experiment, fix-x"
    assert_includes lines, "    v  5 hours ago  other branches: could not be read"
    forced = Shotgun::Clean.plan([entry(record("u", started: "2026-09-28T07:00:00+00:00"))],
                                 all: true, workspace: WORKSPACE, volume_exists: ->(_) { true },
                                 network_exists: ->(_) { false }, branches: probe)
    assert_includes Shotgun::Clean.listing(forced, now: now), "    u  5 hours ago  other branches: experiment, fix-x"
  end

  def test_listing_prints_no_note_for_an_undelivered_session_with_no_other_branches_or_no_probe
    now = Time.utc(2026, 9, 28, 12, 0, 0)
    none = Shotgun::Clean.plan([entry(record("u", started: "2026-09-28T07:00:00+00:00"))],
                               all: false, workspace: WORKSPACE, volume_exists: ->(_) { true },
                               network_exists: ->(_) { false }, branches: ->(_) { [] })
    assert_includes Shotgun::Clean.listing(none, now: now), "    u  5 hours ago"
    assert_includes Shotgun::Clean.listing(plan_of([entry(record("u", started: "2026-09-28T07:00:00+00:00"))]), now: now),
                    "    u  5 hours ago"
  end

  def test_the_branch_names_are_printable
    action = Shotgun::Clean::Action.new(kind: "volume", branches: ["a\e[31mb"])
    assert_equal "other branches: a?[31mb", Shotgun::Clean.branches_note(action)
  end

  def test_the_probe_runs_only_for_undelivered_volumes_and_json_is_unchanged
    asked = []
    probe = ->(rec) { asked << rec["id"]; %w[x] }
    exit = Shotgun::Lifecycle.exit_record(code: 3, reason: "launch_failed")
    plan = Shotgun::Clean.plan([entry(record("d", delivered: true)), entry(record("r"), state: "running"),
                                entry(record("n"), exit: exit), entry(record("u")), entry(record("g"))],
                               all: true, workspace: WORKSPACE, volume_exists: ->(v) { v != "vol-g" },
                               network_exists: ->(_) { false }, branches: probe)
    assert_equal %w[u], asked
    action = plan.actions.find { |a| a.session_id == "u" && a.kind == "volume" }
    assert_equal %w[x], action.branches
    assert_equal %w[kind target session_id repo reason], action.to_json_h.keys
  end

  def test_remove_shells_out_to_podman_volume_rm_once_per_name
    ran = []
    removed = Shotgun::Clean.remove(%w[vol-a vol-b], runner: ->(argv) { ran << argv; 0 })
    assert_equal 2, removed
    assert_equal [["podman", "volume", "rm", "vol-a"], ["podman", "volume", "rm", "vol-b"]], ran
  end

  def test_remove_counts_an_already_gone_volume_as_removed
    # exit 125 is podman volume rm's "no such volume": someone else cleaned
    # concurrently; both cleans reporting failure would be worse than either
    # trusting the other
    removed = Shotgun::Clean.remove(%w[vol-a],
                                    runner: ->(_argv) { 125 },
                                    inspect: ->(_name) { ["", "Error: no such volume", nil] })
    assert_equal 1, removed
  end

  def test_remove_raises_on_a_failed_removal
    error = assert_raises(Shotgun::Error) do
      Shotgun::Clean.remove(%w[vol-a], runner: ->(_argv) { 1 }, inspect: ->(_name) { ["", "", nil] })
    end
    assert_match(/podman volume rm vol-a failed/, error.message)
  end

  def test_default_runner_returns_the_real_exit_status
    runner = Shotgun::Clean.send(:default_runner)
    assert_equal 0, runner.call(%w[sh -c true])
    assert_equal 125, runner.call(["sh", "-c", "exit 125"])
    assert_equal 2, runner.call(["sh", "-c", "exit 2"])
    assert_nil runner.call(["/nonexistent/podman", "volume", "rm", "x"])
  end

  def test_remove_raises_when_podman_is_missing
    error = assert_raises(Shotgun::Error) { Shotgun::Clean.remove(%w[vol-a], runner: ->(_argv) { nil }) }
    assert_match(/podman is not installed/, error.message)
  end

  # a StringIO that claims to be a terminal, so confirm actually asks
  Tty = Class.new(StringIO) do
    def tty? = true
  end

  def test_confirm_reads_yes_and_refuses_everything_else
    assert_equal true, Shotgun::Clean.confirm("2 volumes", input: Tty.new("y\n"), output: StringIO.new)
    assert_equal true, Shotgun::Clean.confirm("2 volumes", input: Tty.new("YES\n"), output: StringIO.new)
    assert_equal false, Shotgun::Clean.confirm("2 volumes", input: Tty.new("n\n"), output: StringIO.new)
    assert_equal false, Shotgun::Clean.confirm("2 volumes", input: Tty.new("\n"), output: StringIO.new)
    assert_equal false, Shotgun::Clean.confirm("2 volumes", input: Tty.new("yolo\n"), output: StringIO.new)
    # EOF (closed stdin) is a no, never a yes
    assert_equal false, Shotgun::Clean.confirm("2 volumes", input: Tty.new(""), output: StringIO.new)
  end

  def test_confirm_names_lost_work_only_when_undelivered_sessions_are_at_stake
    out = StringIO.new
    assert_equal true, Shotgun::Clean.confirm("2 volumes", undelivered: 1, input: Tty.new("y\n"), output: out)
    assert_match(/1 undelivered session: may lose uncommitted work and undelivered commits\)/, out.string)
    plain = StringIO.new
    Shotgun::Clean.confirm("2 volumes", input: Tty.new("n\n"), output: plain)
    assert_equal "Remove 2 volumes? [y/N] ", plain.string
  end

  def test_confirm_asks_only_on_a_tty
    asked = StringIO.new("y\n")
    def asked.tty? = false
    out = StringIO.new
    assert_equal false, Shotgun::Clean.confirm("1 volume", input: asked, output: out)
    assert_empty out.string, "the question is not even printed without a tty"
  end

  private

  def with_home
    home = File.join(@tmp, "home")
    FileUtils.mkdir_p(home)
    old = ENV["HOME"]
    ENV["HOME"] = home
    yield home
  ensure
    ENV["HOME"] = old
  end
end
