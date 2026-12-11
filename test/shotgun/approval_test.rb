require_relative "../test_helper"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

class Shotgun::ApprovalTest < Minitest::Test
  # Each test gets a throwaway $HOME and a repo inside it.
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    @repo = File.join(@home, "dev", "client")
    FileUtils.mkdir_p(File.join(@home, ".bundle"))
    FileUtils.mkdir_p(@repo)
    @old_home = ENV["HOME"]
    ENV["HOME"] = @home
    @store = Shotgun::Approval.store_path
  end

  def teardown
    ENV["HOME"] = @old_home
    FileUtils.rm_rf(@tmp)
  end

  def request(profile: "repo", detected: "repo", raw: ["~/.bundle"], git: false)
    hosts = Shotgun::Paths.expand_and_validate(@repo, raw)
    Shotgun::Approval.request(@repo, detected: detected, profile: profile, raw: raw, hosts: hosts, git: git)
  end

  # A containerfile build-grant request for these exact bytes.
  # @param text [String] the Containerfile content
  def containerfile_request(text, path: "sandbox/Containerfile")
    Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [],
                              containerfile: {path: path, digest: Shotgun::Images.digest(text), text: text})
  end

  # A contract-passing two-instruction recipe.
  def recipe
    "FROM alpine\nUSER dev\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n"
  end

  # A terminal whose answer is typed ahead.
  def tty(answer)
    io = StringIO.new(answer)
    def io.tty? = true
    io
  end

  # @return [String] what was shown; also kept in @output when check raises
  def check(req, input:, yolo: false, change: nil)
    @output = StringIO.new
    Shotgun::Approval.check(req, change: change, yolo: yolo, input: input, output: @output, store: @store)
    @output.string
  end

  def test_store_lives_in_a_protected_dir
    assert_equal File.join(@home, ".config", "shotgun", "approvals.json"), @store
    assert Shotgun::Paths.protected_hit(@store, @home)
  end

  def test_no_request_without_home_paths_or_a_widening_pin
    assert_nil request(raw: [])
    assert_nil request(raw: ["tmp/"])
    assert_nil request(profile: "compose", detected: "compose", raw: [])
  end

  def test_home_paths_and_pins_are_requests
    req = request(profile: "gui-compose", detected: "repo", raw: ["~/.bundle", "tmp/"])
    assert_equal @repo, req.repo
    assert_equal [["~/.bundle", File.join(@home, ".bundle")]], req.paths
    assert_equal ["profile: gui-compose (pinned; detected: repo)",
                  "mount read/write: ~/.bundle → #{File.join(@home, ".bundle")}"], req.lines
    assert request(profile: "compose", detected: "repo", raw: [])
  end

  # exposing a secret is a grant; the patterns are what is approved, and
  # what they match now is shown but never recorded
  def test_unmask_is_a_request_recorded_by_pattern
    req = Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [],
                                    unmask: [".env.test"], exposed: [".env.test", "api/.env.test"])
    assert_equal ["profile: repo (detected)", "expose masked secrets: .env.test",
                  "exposed now: .env.test, api/.env.test"], req.lines
    assert_equal({"profile" => "repo", "paths" => [], "unmask" => [".env.test"]}, req.to_record)

    check(req, input: tty("y\n"))
    same_pattern = Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [],
                                             unmask: [".env.test"], exposed: [])
    assert_equal "", check(same_pattern, input: StringIO.new), "approved patterns don't ask again"
    wider = Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [],
                                      unmask: [".env.*"], exposed: [])
    assert_raises(Shotgun::Error) { check(wider, input: StringIO.new) }
    assert_includes @output.string, "exposed now: nothing"
  end

  def test_no_unmask_keeps_the_record_unchanged
    assert_nil Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [],
                                         unmask: [], exposed: [])
    refute request.to_record.key?("unmask")
  end

  def signing_request(signing: true)
    Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [], git: true, signing: signing)
  end

  def test_signing_is_recorded_only_when_set
    assert_equal({"profile" => "repo", "paths" => [], "git" => true, "signing" => true}, signing_request.to_record)
    refute signing_request(signing: false).to_record.key?("signing")
  end

  def test_signing_line_follows_the_git_line
    lines = signing_request.lines
    assert_equal Shotgun::Approval::GIT_LINE, lines[lines.index(Shotgun::Approval::SIGNING_LINE) - 1]
    assert_equal "signing: hands the agent signing key to the session (readable inside it); " \
                 "commits signed as the agent identity", Shotgun::Approval::SIGNING_LINE
    refute_includes signing_request(signing: false).lines, Shotgun::Approval::SIGNING_LINE
  end

  def test_an_approval_saved_without_signing_still_matches_and_signing_asks_again
    Shotgun::Approval.save(signing_request(signing: false), @store)
    assert Shotgun::Approval.approved?(signing_request(signing: false), @store)
    refute Shotgun::Approval.approved?(signing_request, @store)
  end

  # D29: --git covers git mode, never the signing grant
  def test_git_flag_does_not_cover_signing
    asks = Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [],
                                     git: false, signing: true, git_flag: true)
    refute_nil asks
    assert_equal ["profile: repo (detected)", Shotgun::Approval::SIGNING_LINE], asks.lines
    assert_equal({"profile" => "repo", "paths" => [], "signing" => true}, asks.to_record)
  end

  def test_nothing_to_approve_passes_silently
    assert_equal "", check(nil, input: StringIO.new)
  end

  def test_refuses_without_a_tty_and_shows_the_request
    error = assert_raises(Shotgun::Error) { check(request, input: StringIO.new("y\n")) }
    assert_match(/no terminal/, error.message)
    assert_match(/--yolo/, error.message)
    assert_match(%r{mount read/write: ~/\.bundle}, @output.string)
    refute File.exist?(@store)
  end

  def test_yes_approves_and_remembers_the_exact_request
    out = check(request, input: tty("y\n"))
    assert_match(/approve and remember for this repo\? \[y\/N\]/, out)
    assert_equal({@repo => {"profile" => "repo", "paths" => [["~/.bundle", File.join(@home, ".bundle")]]}},
                 JSON.parse(File.read(@store)))
    assert_equal 0o600, File.stat(@store).mode & 0o777
    # approved: no prompt, even without a terminal
    assert_equal "", check(request, input: StringIO.new)
  end

  def test_changed_request_asks_again
    check(request, input: tty("yes\n"))
    FileUtils.mkdir_p(File.join(@home, ".cache"))
    [request(raw: ["~/.bundle", "~/.cache"]),
     request(profile: "gui", detected: "repo"),
     request(profile: "compose", detected: "compose")].each do |changed|
      assert_raises(Shotgun::Error) { check(changed, input: StringIO.new) }
    end
  end

  def test_approval_is_per_repo
    check(request, input: tty("y\n"))
    other = File.join(@home, "dev", "other")
    FileUtils.mkdir_p(other)
    req = Shotgun::Approval.request(other, detected: "repo", profile: "repo",
                                           raw: ["~/.bundle"], hosts: [File.join(@home, ".bundle")])
    assert_raises(Shotgun::Error) { check(req, input: StringIO.new) }
  end

  def test_anything_but_yes_declines
    ["\n", "n\n", "nope\n", ""].each do |answer|
      error = assert_raises(Shotgun::Error, answer) { check(request, input: tty(answer)) }
      assert_match(/not approved/, error.message)
    end
    refute File.exist?(@store)
  end

  def test_yolo_approves_without_asking_or_saving
    assert_equal "", check(request, input: StringIO.new, yolo: true)
    refute File.exist?(@store)
  end

  def test_malformed_store_is_a_shotgun_error
    FileUtils.mkdir_p(File.dirname(@store))
    File.write(@store, "{nope")
    error = assert_raises(Shotgun::Error) { check(request, input: StringIO.new) }
    assert_match(/malformed approvals/, error.message)
  end

  def test_git_request_lines_and_record
    req = request(raw: [], git: true)
    assert_equal ["profile: repo (detected)",
                  "git: host repo read-only at /host, agent commits in a private clone at /workspace"], req.lines
    assert_equal({"profile" => "repo", "paths" => [], "git" => true}, req.to_record)
    refute Shotgun::Approval.approved?(req, @store)
    # an approval of the same request without the grant doesn't cover it
    FileUtils.mkdir_p(File.dirname(@store))
    File.write(@store, JSON.generate(@repo => {"profile" => "repo", "paths" => []}))
    refute Shotgun::Approval.approved?(req, @store)
    Shotgun::Approval.save(req, @store)
    assert Shotgun::Approval.approved?(req, @store)
    assert_equal "", check(req, input: StringIO.new)
  end

  def test_legacy_record_still_approved
    bundle = File.join(@home, ".bundle")
    FileUtils.mkdir_p(File.dirname(@store))
    File.write(@store, JSON.generate(@repo => {"profile" => "compose", "paths" => [["~/.bundle", bundle]]}))
    req = request(profile: "compose", detected: "repo", git: false)
    refute req.to_record.key?("git")
    assert Shotgun::Approval.approved?(req, @store)
    assert_equal "", check(req, input: StringIO.new)
  end

  # --- containerfile build grant -------------------------------------------

  def test_containerfile_grant_is_a_request_on_its_own
    text = recipe
    req = containerfile_request(text)
    assert_equal @repo, req.repo
    assert_equal({path: "sandbox/Containerfile", digest: Shotgun::Images.digest(text), text: text},
                 req.containerfile)
    assert_equal ["build sandbox image from: sandbox/Containerfile (4 instructions)",
                  "FROM alpine", "USER dev", "WORKDIR /workspace", "ENTRYPOINT [\"e\"]",
                  "profile: repo (detected)"], req.lines
  end

  def test_containerfile_key_appears_in_the_record_only_when_granted
    refute request.to_record.key?("containerfile")
    assert containerfile_request(recipe).to_record.key?("containerfile")
    assert_equal({"path" => "sandbox/Containerfile", "digest" => Shotgun::Images.digest(recipe),
                  "text" => recipe}, containerfile_request(recipe).to_record["containerfile"])
  end

  def test_containerfile_yes_saves_the_exact_bytes_and_is_silent_after
    out = check(containerfile_request(recipe), input: tty("y\n"))
    assert_match(/build sandbox image from: sandbox\/Containerfile \(4 instructions\)/, out)
    assert_match(/FROM alpine/, out)
    assert_equal({@repo => {"profile" => "repo", "paths" => [],
                            "containerfile" => {"path" => "sandbox/Containerfile",
                                                "digest" => Shotgun::Images.digest(recipe),
                                                "text" => recipe}}},
                 JSON.parse(File.read(@store)))
    # approved exact bytes: silent on every later unchanged run
    assert_equal "", check(containerfile_request(recipe), input: StringIO.new)
  end

  def test_changed_containerfile_prompts_with_the_diff_and_replaces_the_record
    old_text = recipe
    new_text = old_text + "RUN apk add chromium\n"
    check(containerfile_request(old_text), input: tty("y\n"))

    changed = containerfile_request(new_text)
    assert changed.approved_containerfile, "store digest ≠ current digest marks the request changed"
    assert_equal({digest: Shotgun::Images.digest(old_text), text: old_text}, changed.approved_containerfile)
    out = check(changed, input: tty("yes\n"))
    assert_match(/build sandbox image from: sandbox\/Containerfile changed since approval:/, out)
    assert_match(/\+ RUN apk add chromium/, out)
    stored = JSON.parse(File.read(@store))[@repo]["containerfile"]
    assert_equal Shotgun::Images.digest(new_text), stored["digest"]
    assert_equal new_text, stored["text"]
    assert_equal "", check(containerfile_request(new_text), input: StringIO.new)
  end

  def test_declined_containerfile_change_leaves_the_store_unchanged
    check(containerfile_request(recipe), input: tty("y\n"))
    before = JSON.parse(File.read(@store))[@repo]

    error = assert_raises(Shotgun::Error) { check(containerfile_request(recipe + "RUN apk add chromium\n"), input: tty("n\n")) }
    assert_match(/not approved/, error.message)
    assert_equal before, JSON.parse(File.read(@store))[@repo]
  end

  def test_containerfile_yolo_is_never_saved
    assert_equal "", check(containerfile_request(recipe), input: StringIO.new, yolo: true)
    refute File.exist?(@store)
  end

  def test_changed_containerfile_prompts_even_without_a_terminal
    check(containerfile_request(recipe), input: tty("y\n"))
    error = assert_raises(Shotgun::Error) { check(containerfile_request(recipe + "RUN apk add chromium\n"), input: StringIO.new("y\n")) }
    assert_match(/no terminal/, error.message)
    assert_match(/changed since approval/, @output.string)
    assert_match(/\+ RUN apk add chromium/, @output.string)
  end

  # --- profile changes since the last launch ---------------------------------

  # A scan of a repo with these markers.
  def facts(compose: [], gui: [])
    Shotgun::RepoFacts.new(has_compose_file: compose.any?, has_gui_markers: gui.any?, name: "client",
                           compose_markers: compose, gui_markers: gui)
  end

  def change(profile, facts: facts(compose: ["compose.yml"], gui: ["app.desktop"]))
    Shotgun::Approval.profile_change(@repo, profile: profile, facts: facts, store: @store)
  end

  # Records profile as the repo's last launch (an unseen repo is silent).
  def launched(profile)
    check(nil, input: StringIO.new, change: change(profile)) if change(profile)
  end

  def stored
    JSON.parse(File.read(@store))[@repo]
  end

  def check_change(profile, input:, request: nil, yolo: false, facts: nil)
    @output = StringIO.new
    ch = facts ? change(profile, facts: facts) : change(profile)
    Shotgun::Approval.check(request, change: ch, yolo: yolo, input: input, output: @output, store: @store)
    @output.string
  end

  def test_unseen_repo_records_its_profile_silently
    ch = change("compose")
    assert_nil ch.from
    refute ch.wider?
    assert_equal "", check_change("compose", input: StringIO.new)
    assert_equal({"launched_profile" => "compose"}, stored)
  end

  def test_same_profile_is_no_change_and_writes_nothing
    launched("repo")
    before = File.mtime(@store)
    assert_nil change("repo")
    assert_equal "", check(nil, input: StringIO.new)
    assert_equal before, File.mtime(@store)
  end

  def test_narrower_change_is_recorded_silently
    launched("gui-compose")
    refute change("compose").wider?
    assert_equal "", check_change("compose", input: StringIO.new)
    assert_equal "compose", stored["launched_profile"]
  end

  def test_wider_change_shows_the_change_and_its_trigger_and_records_on_yes
    launched("repo")
    out = check_change("compose", input: tty("y\n"))
    assert_match(/the detected profile widened since the last launch/, out)
    assert_match(/^  profile: repo → compose$/, out)
    assert_match(/^  detected from: compose\.yml$/, out)
    refute_match(/app\.desktop/, out, "gui markers don't explain a compose grant")
    assert_match(%r{approve and remember for this repo\? \[y/N\]}, out)
    assert_equal "compose", stored["launched_profile"]
    assert_equal "", check(nil, input: StringIO.new), "approved: silent after"
  end

  def test_wider_change_declined_refuses_and_keeps_the_record
    launched("repo")
    error = assert_raises(Shotgun::Error) { check_change("gui", input: tty("n\n")) }
    assert_match(/not launching: profile change not approved/, error.message)
    assert_match(/detected from: app\.desktop/, @output.string)
    assert_equal "repo", stored["launched_profile"]
  end

  def test_compose_and_gui_each_widen_the_other
    launched("compose")
    assert_raises(Shotgun::Error) { check_change("gui", input: tty("n\n")) }
    check_change("gui", input: tty("y\n"))
    error = assert_raises(Shotgun::Error) { check_change("compose", input: StringIO.new) }
    assert_match(/no terminal/, error.message)
  end

  def test_wider_change_without_a_tty_refuses
    launched("repo")
    error = assert_raises(Shotgun::Error) { check_change("gui-compose", input: StringIO.new("y\n")) }
    assert_match(/not launching: this profile change is not approved and there is no terminal/, error.message)
    assert_match(/--yolo/, error.message)
    assert_match(/profile: repo → gui-compose/, @output.string)
    assert_match(/detected from: compose\.yml, app\.desktop/, @output.string)
    assert_equal "repo", stored["launched_profile"]
  end

  def test_yolo_approves_a_wider_change_without_asking_or_recording
    launched("repo")
    assert_equal "", check_change("compose", input: StringIO.new, yolo: true)
    assert_equal "repo", stored["launched_profile"]
  end

  def test_yolo_records_nothing_for_an_unseen_repo
    assert_equal "", check_change("compose", input: StringIO.new, yolo: true)
    refute File.exist?(@store)
  end

  def test_recording_a_profile_keeps_the_approval_and_vice_versa
    check(request, input: tty("y\n"))
    approved = stored
    Shotgun::Approval.record_profile(@repo, "repo", @store)
    assert_equal approved.merge("launched_profile" => "repo"), stored
    assert Shotgun::Approval.approved?(request, @store), "the launch record never expires an approval"
    Shotgun::Approval.save(request, @store)
    assert_equal "repo", stored["launched_profile"], "saving an approval keeps the launch record"
  end

  def test_wider_change_under_a_new_request_asks_once
    launched("repo")
    req = request(profile: "compose", detected: "compose", raw: ["~/.bundle"])
    out = check_change("compose", input: tty("y\n"), request: req)
    assert_equal 1, out.scan("approve and remember").size
    assert_match(/^  profile since the last launch: repo → compose$/, out)
    assert_match(%r{mount read/write: ~/\.bundle}, out)
    assert_equal "compose", stored["launched_profile"]
    assert Shotgun::Approval.approved?(req, @store)
  end

  def test_an_approved_request_covers_its_profile
    req = request(profile: "compose", detected: "repo", raw: [])
    check(req, input: tty("y\n"))
    Shotgun::Approval.record_profile(@repo, "repo", @store)
    # repo → compose is wider, but the saved approval of this exact request
    # already names compose: no second prompt, and the record catches up
    assert_equal "", check_change("compose", input: StringIO.new, request: req)
    assert_equal "compose", stored["launched_profile"]
  end

  def test_legacy_record_without_a_launch_profile_uses_the_approved_profile
    FileUtils.mkdir_p(File.dirname(@store))
    File.write(@store, JSON.generate(@repo => {"profile" => "repo", "paths" => []}))
    assert_equal "repo", change("compose").from
    assert_nil change("repo"), "same as the approved profile: no change"
    assert_raises(Shotgun::Error) { check_change("compose", input: StringIO.new) }
    check_change("compose", input: tty("y\n"))
    assert_equal({"profile" => "repo", "paths" => [], "launched_profile" => "compose"}, stored)
  end

  def headless(req, change: nil, yolo: false, input: StringIO.new("y\n"))
    @output = StringIO.new
    Shotgun::Approval.check(req, change: change, yolo: yolo, headless: true, input: input,
                                 output: @output, store: @store)
  end

  def test_headless_aborts_an_unapproved_request_even_with_a_yes_waiting_on_a_tty
    error = assert_raises(Shotgun::ApprovalRequired) { headless(request, input: tty("y\n")) }
    assert_equal "request_not_approved", error.reason
    assert_equal @repo, error.repo
    assert_includes error.lines.join("\n"), "~/.bundle"
    refute File.exist?(@store)
  end

  def test_headless_proceeds_on_a_saved_approval_and_on_no_request
    Shotgun::Approval.save(request, @store)
    headless(request)
    headless(nil)
  end

  def test_headless_aborts_a_widened_profile_without_recording_it
    launched("repo")
    error = assert_raises(Shotgun::ApprovalRequired) { headless(nil, change: change("compose")) }
    assert_equal "profile_change_not_approved", error.reason
    assert_equal "repo", stored["launched_profile"]
  end

  def test_headless_rejects_yolo
    assert_raises(Shotgun::Error) { headless(request, yolo: true) }
  end

  # hosts .pi-sandbox adds beyond a host-side --egress widen the host's policy
  def test_egress_hosts_beyond_the_flag_are_a_request
    req = Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [],
                                    egress: ["paste.example.com"])
    assert_equal ["profile: repo (detected)", "egress allow beyond --egress: paste.example.com"], req.lines
    assert_equal({"profile" => "repo", "paths" => [], "egress" => ["paste.example.com"]}, req.to_record)
    check(req, input: tty("y\n"))
    again = Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [],
                                      egress: ["paste.example.com"])
    assert_equal "", check(again, input: StringIO.new), "approved hosts don't ask again"
    error = assert_raises(Shotgun::ApprovalRequired) do
      headless(Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [],
                                         egress: ["paste.example.com", "more.example.com"]))
    end
    assert_equal "request_not_approved", error.reason
  end

  def test_no_egress_grant_makes_no_request
    assert_nil Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [], egress: [])
    refute request.to_record.key?("egress")
  end

  # .pi-sandbox choosing an agent forwards its credentials: a grant
  def test_an_agent_chosen_by_the_repo_is_a_request
    req = Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [], agent: "claude")
    assert_equal "profile: repo (detected)", req.lines.first
    assert_match(%r{\Aagent: claude \(forwards read-only: ~/.claude/.credentials.json, ~/.claude/settings.json \(filtered\), }, req.lines.last)
    assert_equal({"profile" => "repo", "paths" => [], "agent" => "claude"}, req.to_record)
    error = assert_raises(Shotgun::ApprovalRequired) { headless(req) }
    assert_equal "request_not_approved", error.reason
    check(req, input: tty("y\n"))
    again = Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [], agent: "claude")
    assert_equal "", check(again, input: StringIO.new), "an approved agent doesn't ask again"
    other = Shotgun::Approval.request(@repo, detected: "repo", profile: "repo", raw: [], hosts: [], agent: "codex")
    assert_raises(Shotgun::ApprovalRequired, "another agent is a new grant") { headless(other) }
    refute request.to_record.key?("agent")
  end

  # the launcher reports "blocked" exactly while the y/N is being read
  def test_waiting_brackets_the_answer_and_only_when_asking
    calls = []
    waiting = ->(blocked) { calls << [blocked, @output.string.end_with?("[y/N] ")] }
    @output = StringIO.new
    Shotgun::Approval.check(request, input: tty("y\n"), output: @output, store: @store, waiting: waiting)
    assert_equal [[true, true], [false, true]], calls

    calls.clear
    Shotgun::Approval.check(request, input: tty(""), output: StringIO.new, store: @store, waiting: waiting)
    assert_empty calls, "an approved request asks nothing"
    Shotgun::Approval.check(request(raw: ["~/.other"]), yolo: true, store: @store, waiting: waiting)
    assert_empty calls, "--yolo asks nothing"
    assert_raises(Shotgun::Error) do
      Shotgun::Approval.check(request(raw: ["~/.third"]), input: StringIO.new("y\n"), output: StringIO.new,
                                                          store: @store, waiting: waiting)
    end
    assert_empty calls, "no terminal, no wait"
    assert_raises(Shotgun::Error) do
      Shotgun::Approval.check(request(raw: ["~/.fourth"]), input: tty("n\n"), output: StringIO.new,
                                                           store: @store, waiting: waiting)
    end
    assert_equal [true, false], calls.map(&:first), "a declined answer still ends the wait"
  end

  # The host's --git and --profile cover what .pi-sandbox asks for: a git
  # grant and a narrowing pin then ask for nothing, so a fresh worktree whose
  # realpath no approval names launches headless.
  def test_flags_covering_git_and_a_pin_make_no_request
    flagged = lambda do |**kw|
      Shotgun::Approval.request(@repo, detected: "compose", profile: "repo", raw: [], hosts: [], git: true, **kw)
    end
    assert_nil flagged.call(profile_flag: true, git_flag: true)
    refute_nil flagged.call(profile_flag: true), "git = true without --git still asks"
    refute_nil flagged.call(git_flag: true), "the pin without --profile still asks"
    assert_nil Shotgun::Approval.check(nil, headless: true)
  end

  def test_flags_do_not_cover_anything_else
    hosts = Shotgun::Paths.expand_and_validate(@repo, ["~/.bundle"])
    req = Shotgun::Approval.request(@repo, detected: "compose", profile: "repo", raw: ["~/.bundle"], hosts: hosts,
                                           git: true, profile_flag: true, git_flag: true)
    refute_nil req
    assert_includes req.lines, "profile: repo (--profile; detected: compose)"
    refute_includes req.lines, Shotgun::Approval::GIT_LINE, "--git already decided git mode"
    assert_equal true, req.to_record["git"], "the record is the same as without the flags"
    error = assert_raises(Shotgun::ApprovalRequired) { Shotgun::Approval.check(req, headless: true, output: StringIO.new, store: @store) }
    assert_equal "request_not_approved", error.reason
  end

  # an approval given at the detected (wider) profile covers the same grants
  # when a supervisor's --profile narrows; never the other way round
  def test_an_approval_at_a_wider_profile_covers_a_flag_narrowed_request
    hosts = Shotgun::Paths.expand_and_validate(@repo, ["~/.bundle"])
    make = lambda do |profile, flag|
      Shotgun::Approval.request(@repo, detected: "compose", profile: profile, raw: ["~/.bundle"], hosts: hosts,
                                       profile_flag: flag)
    end
    Shotgun::Approval.check(make.call("compose", false), input: tty("y"), output: StringIO.new, store: @store)
    assert_nil Shotgun::Approval.check(make.call("repo", true), headless: true, store: @store)
    assert_raises(Shotgun::ApprovalRequired) do
      Shotgun::Approval.check(make.call("repo", false), headless: true, output: StringIO.new, store: @store)
    end

    File.write(@store, JSON.generate(@repo => {"profile" => "repo", "paths" => [["~/.bundle", hosts.first]]}))
    assert_raises(Shotgun::ApprovalRequired, "a narrower approval never covers a wider flag request") do
      Shotgun::Approval.check(make.call("compose", true), headless: true, output: StringIO.new, store: @store)
    end
  end
end
