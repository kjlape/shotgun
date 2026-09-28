require_relative "../test_helper"
require "fileutils"
require "tmpdir"

# Pure classification, candidates, times and listing for `shotgun clean`.
# Podman is never called here; running ids and volume existence are injected.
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

  def test_classify_buckets_by_running_and_delivered
    asked = []
    exists = ->(v) { asked << v; !v.start_with?("gone") }
    running = "20260928-090000-rrrr"
    records = [
      record("20260928-090000-rrrr"),                                    # running
      record("20260928-080000-kkkk", delivered: true),                   # removable
      record("20260928-070000-uuuu", delivered: false),                  # undelivered
      record("20260928-060000-gggg", delivered: true, volume: "gone-1"), # gone, was delivered
      record("20260928-050000-hhhh", delivered: false, volume: "gone-2") # gone, never delivered
    ]
    buckets = Shotgun::Clean.classify(records, running: [running], exists: exists)
    assert_equal [%w[20260928-090000-rrrr], %w[20260928-080000-kkkk],
                  %w[20260928-070000-uuuu], %w[20260928-060000-gggg 20260928-050000-hhhh]],
                 buckets.values_at("running", "removable", "undelivered", "gone")
                        .map { |b| b.map { |r| r["id"] } }
    # the running session's volume was never probed
    assert_equal %w[vol-20260928-080000-kkkk vol-20260928-070000-uuuu gone-1 gone-2], asked
  end

  def test_classify_keeps_the_callers_order_session_all_newest_first
    exists = ->(_) { true }
    # Session.all returns newest started first; the CLI passes that order
    # through, and classification preserves it within each bucket
    records = [
      record("20260928-090000-bbbb", delivered: true, started: "2026-09-28T09:00:00+00:00"),
      record("20260928-080000-aaaa", delivered: true, started: "2026-09-28T08:00:00+00:00")
    ]
    buckets = Shotgun::Clean.classify(records, running: [], exists: exists)
    assert_equal %w[20260928-090000-bbbb 20260928-080000-aaaa], buckets["removable"].map { |r| r["id"] }
  end

  def test_classify_asks_exists_exactly_once_per_not_running_volume
    asked = []
    exists = ->(v) { asked << v; true }
    records = [record("20260928-080000-aaaa", delivered: true), record("20260928-090000-rrrr")]
    Shotgun::Clean.classify(records, running: %w[20260928-090000-rrrr], exists: exists)
    assert_equal %w[vol-20260928-080000-aaaa], asked
  end

  def test_candidates_respects_the_all_flag
    exists = ->(_) { true }
    records = [
      record("20260928-090000-rrrr"),
      record("20260928-080000-kkkk", delivered: true),
      record("20260928-070000-uuuu", delivered: false)
    ]
    buckets = Shotgun::Clean.classify(records, running: %w[20260928-090000-rrrr], exists: exists)
    assert_equal %w[20260928-080000-kkkk], Shotgun::Clean.candidates(buckets, all: false).map { |r| r["id"] }
    assert_equal %w[20260928-080000-kkkk 20260928-070000-uuuu],
                 Shotgun::Clean.candidates(buckets, all: true).map { |r| r["id"] }
  end

  def test_relative_time_buckets
    now = Time.new(2026, 9, 28, 12, 0, 0)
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

  def test_listing_omits_empty_sections_and_counts
    exists = ->(v) { v != "gone" }
    records = [
      record("20260928-090000-rrrr", started: "2026-09-28T09:00:00+00:00"),
      record("20260928-080000-kkkk", delivered: true, started: "2026-09-28T08:00:00+00:00"),
      record("20260928-070000-uuuu", delivered: false, started: "2026-09-28T07:00:00+00:00"),
      record("20260928-060000-gggg", delivered: true, volume: "gone", started: "2026-09-28T06:00:00+00:00")
    ]
    buckets = Shotgun::Clean.classify(records, running: %w[20260928-090000-rrrr], exists: exists)
    now = Time.new(2026, 9, 28, 12, 0, 0)
    assert_equal [
      "1 removable volume (delivered), 1 undelivered volume, 1 session still running",
      "",
      "removable (delivered, not running):",
      "    20260928-080000-kkkk  4 hours ago",
      "",
      "undelivered — kept unless you run clean --all:",
      "    20260928-070000-uuuu  5 hours ago",
      "",
      "running — never removed:",
      "    20260928-090000-rrrr  3 hours ago",
      "",
      "already cleaned up: 1 volume"
    ], Shotgun::Clean.listing(buckets, now: now)
  end

  def test_listing_with_only_one_bucket_per_line
    exists = ->(_) { true }
    buckets = Shotgun::Clean.classify(
      [record("20260928-080000-kkkk", delivered: true, started: "2026-09-28T08:00:00+00:00")],
      running: [], exists: exists
    )
    now = Time.new(2026, 9, 28, 12, 0, 0)
    assert_equal [
      "1 removable volume (delivered), 0 undelivered volumes, 0 sessions still running",
      "",
      "removable (delivered, not running):",
      "    20260928-080000-kkkk  4 hours ago"
    ], Shotgun::Clean.listing(buckets, now: now)
  end

  def test_nothing_to_clean
    assert Shotgun::Clean.nothing?(Shotgun::Clean.classify([], running: [], exists: ->(_) { true }))
    buckets = Shotgun::Clean.classify([record("20260928-080000-kkkk", delivered: true)],
                                      running: [], exists: ->(_) { true })
    refute Shotgun::Clean.nothing?(buckets)
    # gone is history: a fully cleaned-up repo reads as nothing to do
    gone = Shotgun::Clean.classify([record("20260928-060000-gggg", volume: "nope")],
                                   running: [], exists: ->(_) { false })
    assert Shotgun::Clean.nothing?(gone)
  end
end
