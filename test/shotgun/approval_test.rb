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

  # A terminal whose answer is typed ahead.
  def tty(answer)
    io = StringIO.new(answer)
    def io.tty? = true
    io
  end

  # @return [String] what was shown; also kept in @output when check raises
  def check(req, input:, yolo: false)
    @output = StringIO.new
    Shotgun::Approval.check(req, yolo: yolo, input: input, output: @output, store: @store)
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
end
