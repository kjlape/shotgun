require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "shellwords"
require "tmpdir"
require "pty"
require "English"

module Shotgun
  # `shotgun clean` end to end through the CLI, with podman replaced by a PATH
  # shim (the same pattern as cli_deliver_test.rb): `volume inspect` answers
  # from <shim>/volumes/<name>, `ps` prints <shim>/running, and `volume rm`
  # fails the run with exit 99 unless a test opts in via an executable
  # <shim>/rm-allowed — listing mode must never delete. With rm allowed, a
  # <shim>/rm-exit file makes rm exit with its code instead (125 also drops
  # the volume, as if a concurrent clean took it); on success rm echoes the
  # name to stdout, like real podman.
  class CliCleanTest < Minitest::Test
    SHIM = <<~'SH'
      #!/bin/sh
      d=$(dirname "$0")
      if [ "$1" = volume ] && [ "$2" = rm ]; then
        # rm takes the volume name as $3; remove the placeholder file too, so
        # tests can assert "gone"
        name=$3
        if [ -x "$d/rm-allowed" ]; then
          if [ -f "$d/rm-exit" ]; then
            code=$(cat "$d/rm-exit")
            if [ "$code" = 125 ]; then rm -f "$d/volumes/$name"; echo "Error: no such volume $name" >&2
            else echo "Error: volume $name is being used" >&2; fi
            exit "$code"
          fi
          rm -f "$d/volumes/$name"; echo "$name"; exit 0
        fi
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
      assert_equal 2, status.exitstatus, err
      assert_equal <<~OUT, out
        1 removable volume (delivered), 1 undelivered volume, 1 session still running

        removable (delivered, not running):
            20260928-080000-kkkk  just now

        undelivered — kept unless you run clean --all (discarding loses any uncommitted work and undelivered commits in them):
            20260928-070000-uuuu  just now

        running — never removed:
            20260928-090000-rrrr  just now

        already cleaned up: 1 volume
      OUT
      assert_match(/\Ashotgun: nothing removed: no terminal to confirm deletion on/, err)
      assert_equal false, record("20260928-070000-uuuu")["delivered"]
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk"))), "nothing deleted"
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

    def test_removes_delivered_volumes_after_a_yes
      session("20260928-080000-kkkk", delivered: true)
      allow_shim_rm

      out, _err, status = pty_clean("y\n")
      assert_equal 0, status.exitstatus
      assert_match(/1 removable volume \(delivered\), 0 undelivered volumes/, out)
      assert_match(/removed #{Regexp.quote(volume("20260928-080000-kkkk"))}\s*removed 1 volume\s*\z/, out)
      assert_equal true, record("20260928-080000-kkkk")["delivered"]
      refute File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk"))), "shim volume gone"

      # second run: the volume is gone, the record reads delivered, nothing to do
      out, _err, status = clean(@repo)
      assert_equal 0, status.exitstatus
      assert_equal "nothing to clean\n", out
    end

    def test_prints_each_removed_volume_once
      session("20260928-080000-kkkk", delivered: true)
      allow_shim_rm

      out, _err, status = pty_clean("y\n")
      assert_equal 0, status.exitstatus
      assert_equal 1, out.scan(volume("20260928-080000-kkkk")).size, out
    end

    def test_a_volume_already_gone_counts_as_removed
      session("20260928-080000-kkkk", delivered: true)
      allow_shim_rm
      File.write(File.join(@shim, "rm-exit"), "125")

      out, _err, status = pty_clean("y\n")
      assert_equal 0, status.exitstatus, out
      assert_match(/removed 1 volume\s*\z/, out)
      refute_match(/not installed/, out)
    end

    def test_a_failed_removal_reports_it_without_usage
      session("20260928-080000-kkkk", delivered: true)
      session("20260928-070000-jjjj", delivered: true)
      allow_shim_rm
      File.write(File.join(@shim, "rm-exit"), "2")

      out, _err, status = pty_clean("y\n")
      assert_equal 2, status.exitstatus, out
      assert_match(/removed 0 volumes\s*shotgun: podman volume rm \S+ failed/, out)
      refute_match(/usage:|not installed/, out)
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk")))
    end

    def test_a_no_removes_nothing
      session("20260928-080000-kkkk", delivered: true)
      allow_shim_rm

      out, _err, status = pty_clean("n\n")
      assert_equal 0, status.exitstatus
      assert_match(/kept 1 volume/, out)
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk"))),
             "the volume still exists after a no"
      assert_equal true, record("20260928-080000-kkkk")["delivered"]
    end

    def test_all_warns_about_uncommitted_work_and_deletes_nothing_without_a_terminal
      session("20260928-070000-uuuu")

      out, err, status = clean(@repo, "--all")
      assert_equal 2, status.exitstatus, err
      assert_match(/discarding loses any uncommitted work/, out)
      assert_match(/nothing removed: no terminal/, err)
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-070000-uuuu"))), "nothing was deleted"
    end

    def test_all_confirm_names_uncommitted_work_on_a_terminal
      session("20260928-070000-uuuu")

      out, _err, status = pty_clean("n\n", "--all")
      assert_equal 0, status.exitstatus
      assert_match(/uncommitted work and undelivered commits in them will be lost\)\? \[y\/N\]/, out)
      assert_match(/kept 1 volume/, out)
    end

    def test_no_terminal_removes_nothing_and_exits_2
      session("20260928-080000-kkkk", delivered: true)

      out, err, status = clean(@repo)
      assert_equal 2, status.exitstatus
      assert_match(/removable \(delivered, not running\):/, out)
      assert_match(/\Ashotgun: nothing removed: no terminal to confirm deletion on\n/, err)
      assert File.exist?(File.join(@shim, "volumes", volume("20260928-080000-kkkk"))), "nothing was deleted"
    end

    def test_defaults_to_the_current_directory
      session("20260928-080000-kkkk", delivered: true)
      out, err, status = Open3.capture3(env, exe, "clean", chdir: @repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/removable \(delivered, not running\):/, out)
      assert_match(/nothing removed/, err)
    end

    def test_rejects_extra_args_and_ignores_yolo
      session("20260928-080000-kkkk", delivered: true)

      _out, err, status = Open3.capture3(env, exe, "clean", @repo, "extra")
      assert_equal 2, status.exitstatus
      assert_match(/usage: .*shotgun clean \[<repo>\] \[--all\]/, err)

      out, err, status = Open3.capture3(env, exe, "--yolo", "clean", "--yolo", @repo)
      # --yolo is no consent: still refused without a terminal
      assert_equal 2, status.exitstatus, err
      assert_match(/removable \(delivered, not running\):/, out)
      assert_match(/nothing removed/, err)
      assert_equal true, record("20260928-080000-kkkk")["delivered"], "listing never changes a record"
    end

    private

    # a session record; its volume exists in the shim unless gone:
    def session(id, delivered: false, gone: false)
      rec = Shotgun::Session.new_record(@repo, id: id, base: "a" * 40)
      rec["delivered"] = delivered
      File.write(File.join(@shim, "volumes", rec["volume"]), "/vol/#{id}") unless gone
      Shotgun::Session.write(@dir, rec)
    end

    def record(id)
      JSON.parse(File.read(File.join(@dir, "#{id}.json")))
    end

    # this repo's shimmed volume name for a session id
    def volume(id)
      Shotgun::Session.volume(@repo, id)
    end

    # let the shim's volume rm succeed (it deletes the placeholder file, like
    # a real podman volume rm would)
    def allow_shim_rm
      File.write(File.join(@shim, "rm-allowed"), "")
      File.chmod(0o755, File.join(@shim, "rm-allowed"))
    end

    def clean(*args)
      Open3.capture3(env, exe, "clean", *args)
    end

    # clean with a real pty, so confirm sees input.tty? and asks; the answer
    # is written to the pty's stdin. The pty echoes typed input, so callers
    # match with regexes, not exact output. Stdout and stderr are both the
    # pty. Runs from inside the repo, like a user would.
    # (PTY.spawn takes no env hash here, hence the sh -c wrapper.)
    def pty_clean(answer, *args)
      command = "cd #{Shellwords.escape(@repo)} && HOME=#{Shellwords.escape(@home)} PATH=#{Shellwords.escape("#{@shim}:#{ENV.fetch('PATH')}")} " \
                "exec #{Shellwords.escape(exe)} clean #{args.map { |a| Shellwords.escape(a) }.join(' ')}"
      out = +""
      PTY.spawn("/bin/sh", "-c", command) do |r, w, pid|
        w.write(answer)
        w.close
        begin
          loop { out << r.readpartial(4096) }
        rescue Errno::EIO, EOFError
          nil
        end
        Process.wait(pid)
      end
      [out.gsub("\r\n", "\n"), "", $CHILD_STATUS]
    end

    def env
      { "HOME" => @home, "PATH" => "#{@shim}:#{ENV.fetch("PATH")}" }
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
