require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"
require "securerandom"

# Cleanup against real podman, scoped to what each test creates: a git-mode
# session's volume is removed right after `deliver --clean` (the readiness
# roadmap's done-when #5), `clean --yes` removes a delivered session's volume
# and prunes the records, and `clean --everywhere` is only ever run as a dry
# run here (it would otherwise touch the machine's own leftovers), listing
# image tags the test made.
class Shotgun::CleanIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"].freeze

  def setup
    super
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    @repo = sandbox_repo(File.join(@tmp, "client"))
    FileUtils.mkdir_p(@home)
    system(*GIT, "init", "-q", "-b", "main", @repo, exception: true)
    File.write(File.join(@repo, ".pi-sandbox"), "git = true\n")
    system(*GIT, "-C", @repo, "add", ".pi-sandbox", exception: true)
    system(*GIT, "-C", @repo, "commit", "-q", "-m", "init", exception: true)
    @tags = []
  end

  def teardown
    # the name twice: `podman untag <image>` alone would strip every name,
    # the default image's own tag included
    @tags&.each { |tag| system("podman", "untag", tag, tag, out: File::NULL, err: File::NULL) }
    super
    FileUtils.rm_rf(@tmp) if @tmp
  end

  def test_deliver_clean_lands_the_commit_and_removes_the_session_volume
    record = launch("git commit -q --allow-empty -m 'agent work'")
    assert volume?(record), "the session left its volume for deliver"

    out, err, status = shotgun("deliver", "--clean", @repo)
    assert_equal 0, status.exitstatus, out + err
    assert_match(/delivered 1 branch/, out)
    assert_match(/^  removed #{Regexp.escape(record["volume"])}$/, out)
    refute volume?(record), "deliver --clean removed the volume"
    log, = Open3.capture2("git", "-C", @repo, "log", "-1", "--format=%s", "shotgun/#{record["id"]}")
    assert_equal "agent work", log.strip

    out, err, status = shotgun("clean", "--yes", @repo)
    assert_equal 0, status.exitstatus, out + err
    assert_match(/^removed 1 session record$/, out)
    assert_empty Shotgun::Session.records(Shotgun::Session.dir(@repo, home: @home))
  end

  def test_clean_keeps_undelivered_work_and_removes_it_once_delivered
    record = launch("git commit -q --allow-empty -m 'agent work'")

    out, err, status = shotgun("clean", "--yes", @repo)
    assert_equal 0, status.exitstatus, out + err
    assert_match(/undelivered — kept/, out)
    assert volume?(record), "undelivered work is never removed by --yes"

    _out, err, status = shotgun("deliver", @repo)
    assert_equal 0, status.exitstatus, err
    out, err, status = shotgun("clean", "--yes", "--json", @repo)
    assert_equal 0, status.exitstatus, out + err
    report = JSON.parse(out)
    assert_equal "removed", report["outcome"]
    assert_equal [["volume", record["volume"], true], ["record", record["id"], true]],
                 report["actions"].map { |a| [a["kind"], a["kind"] == "volume" ? a["target"] : a["session_id"], a["done"]] }
    refute volume?(record)
  end

  # settles `podman unshare git ls-remote` against a real subuid-owned volume
  def test_dry_run_names_an_undelivered_sessions_other_branches
    record = launch("git checkout -q -b experiment && git commit -q --allow-empty -m side && git checkout -q -")
    out, err, status = shotgun("clean", "--dry-run", @repo)
    assert_equal 0, status.exitstatus, out + err
    assert_match(/^    #{Regexp.escape(record["id"])}  .*other branches: experiment$/, out)
    assert volume?(record), "a dry run removes nothing"
  end

  def test_everywhere_dry_run_lists_duplicate_repo_tags_and_changes_nothing
    2.times do
      tag = "localhost/shotgun-cleantest#{SecureRandom.hex(3)}-#{SecureRandom.hex(3)}:repo"
      assert system("podman", "tag", Shotgun::Launch::DEFAULT_IMAGE, tag, out: File::NULL, err: File::NULL)
      @tags << tag
    end

    out, err, status = shotgun("clean", "--everywhere", "--dry-run", "--json")
    assert_equal 0, status.exitstatus, out + err
    untag = JSON.parse(out)["actions"].select { |a| a["kind"] == "image_tag" }.to_h { |a| [a["target"], a["reason"]] }
    @tags.each { |tag| assert_equal "duplicate", untag[tag], "#{tag}: the default image's own tag still names it" }
    @tags.each { |tag| assert system("podman", "image", "exists", tag), "a dry run untags nothing" }
    @tags.each { |tag| system("podman", "untag", tag, tag, out: File::NULL, err: File::NULL) }
    @tags.clear
    assert system("podman", "image", "exists", Shotgun::Launch::DEFAULT_IMAGE), "the default image keeps its tag"
  end

  def test_untagging_removes_only_that_name
    2.times do
      tag = "localhost/shotgun-cleantest#{SecureRandom.hex(3)}-#{SecureRandom.hex(3)}:repo"
      assert system("podman", "tag", Shotgun::Launch::DEFAULT_IMAGE, tag, out: File::NULL, err: File::NULL)
      @tags << tag
    end
    action = Shotgun::Clean::Action.new(kind: "image_tag", target: @tags.first, reason: "duplicate")
    assert_equal 0, Shotgun::Clean.execute([action])
    refute system("podman", "image", "exists", @tags.first), "the tag is gone"
    assert system("podman", "image", "exists", @tags.last), "another tag of the image stays"
    assert system("podman", "image", "exists", Shotgun::Launch::DEFAULT_IMAGE), "the default image keeps its tag"
  end

  private

  def launch(script)
    out, err, status = shotgun("--yolo", @repo, "sh", "-c", script)
    assert_equal 0, status.exitstatus, out + err
    Shotgun::Session.all(Shotgun::Session.dir(@repo, home: @home)).first
  end

  def shotgun(*args)
    Open3.capture3({"HOME" => @home, **podman_engine_env}, exe, *args)
  end

  def volume?(record)
    system("podman", "volume", "exists", record["volume"])
  end
end
