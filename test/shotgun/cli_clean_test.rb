require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  # `shotgun clean` end to end through the CLI, with podman replaced by a PATH
  # shim (the same pattern as cli_deliver_test.rb): `volume inspect` answers
  # from <shim>/volumes/<name>, `ps` prints <shim>/running, and `volume rm`
  # fails the run with exit 99 unless a test opts in via an executable
  # <shim>/rm-allowed — listing mode must never delete.
  class CliCleanTest < Minitest::Test
    SHIM = <<~'SH'
      #!/bin/sh
      d=$(dirname "$0")
      if [ "$1" = volume ] && [ "$2" = rm ]; then
        if [ -x "$d/rm-allowed" ]; then exit 0; fi
        echo "shim: volume rm must not run in this test" >&2; exit 99
      fi
      case "$1" in
        ps) cat "$d/running" 2>/dev/null; exit 0 ;;
        volume)
          for name; do :; done
          if [ -f "$d/volumes/$name" ]; then cat "$d/volumes/$name"; exit 0; fi
          echo "Error: no such volume $name" >&2; exit 125 ;;
      esac
      echo "shim: unexpected podman $*" >&2; exit 99
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @shim = File.join(@tmp, "bin")
      FileUtils.mkdir_p([@home, @repo, File.join(@shim, "volumes")])
      File.write(File.join(@shim, "podman"), SHIM)
      File.chmod(0o755, File.join(@shim, "podman"))
      @dir = Shotgun::Session.dir(@repo, home: @home)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_lists_all_four_buckets_and_deletes_nothing
      session("20260928-090000-rrrr")
      session("20260928-080000-kkkk", delivered: true)
      session("20260928-070000-uuuu")
      session("20260928-060000-gggg", delivered: true, gone: true)
      File.write(File.join(@shim, "running"), "20260928-090000-rrrr\n")

      out, err, status = clean(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal <<~OUT, out
        1 removable volume (delivered), 1 undelivered volume, 1 session still running

        removable (delivered, not running):
            20260928-080000-kkkk  just now

        undelivered — kept unless you run clean --all:
            20260928-070000-uuuu  just now

        running — never removed:
            20260928-090000-rrrr  just now

        already cleaned up: 1 volume
      OUT
      assert_equal false, record("20260928-070000-uuuu")["delivered"]
    end

    def test_no_sessions_prints_nothing_to_clean
      out, err, status = clean(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to clean\n", out
    end

    def test_marks_gone_undelivered_records_delivered_and_stays_silent_after
      session("20260928-060000-gggg", gone: true)

      out, err, status = clean(@repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "nothing to clean\n", out
      assert_equal true, record("20260928-060000-gggg")["delivered"]

      out, _err, status = clean(@repo)
      assert_equal 0, status.exitstatus
      assert_equal "nothing to clean\n", out, "the second run is silent about it"
    end

    def test_defaults_to_the_current_directory
      session("20260928-080000-kkkk", delivered: true)
      out, err, status = Open3.capture3(env, exe, "clean", chdir: @repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/removable \(delivered, not running\):/, out)
    end

    def test_rejects_extra_args_and_ignores_yolo
      session("20260928-080000-kkkk", delivered: true)

      _out, err, status = Open3.capture3(env, exe, "clean", @repo, "extra")
      assert_equal 2, status.exitstatus
      assert_match(/usage: .*shotgun clean \[<repo>\] \[--all\]/, err)

      out, err, status = Open3.capture3(env, exe, "--yolo", "clean", "--yolo", @repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/removable \(delivered, not running\):/, out)
      assert_equal true, record("20260928-080000-kkkk")["delivered"], "listing never flips a record"
    end

    private

    # a session record; its volume exists in the shim unless gone:
    def session(id, delivered: false, gone: false)
      rec = Shotgun::Session.new_record(@repo, id: id, base: "a" * 40,
                                        started: Time.strptime(id[0, 15], "%Y%m%d-%H%M%S"))
      rec["delivered"] = delivered
      File.write(File.join(@shim, "volumes", rec["volume"]), "/vol/#{id}") unless gone
      Shotgun::Session.write(@dir, rec)
    end

    def record(id)
      JSON.parse(File.read(File.join(@dir, "#{id}.json")))
    end

    def clean(*args)
      Open3.capture3(env, exe, "clean", *args)
    end

    def env
      { "HOME" => @home, "PATH" => "#{@shim}:#{ENV.fetch("PATH")}" }
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
