require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  # The backend seam end to end through the CLI, with a fake podman on PATH
  # (as in cli_lifecycle_test.rb): a repo launch names its backend in the
  # summary, the record and the launch event; `shotgun sessions` shows it
  # under BACKEND; `shotgun stop` ends it through podman with today's
  # command; and `shotgun clean` prunes it. The fake's log is the same podman
  # commands the same run made before the seam (D14).
  class BackendSeamAcceptanceTest < Minitest::Test
    FAKE = <<~'SH'
      #!/bin/sh
      echo "$*" >> "$FAKE_DIR/log"
      case "$1" in
        --version) echo "podman version 6.1.4"; exit 0 ;;
        run)
          while [ $# -gt 0 ]; do
            [ "$1" = "--cidfile" ] && printf 'c0ffee00c0ffee00\n' > "$2"
            shift
          done
          : > "$FAKE_DIR/started"
          while [ ! -e "$FAKE_DIR/stopped" ]; do sleep 0.05; done
          exit 143 ;;
        ps)
          if [ "$2" = "-q" ]; then
            id="${4#label=shotgun.session=}"
            grep -qx "$id" "$FAKE_DIR/running" 2>/dev/null && echo c0ffee00c0ffee00
            exit 0
          fi
          cat "$FAKE_DIR/running" 2>/dev/null; exit 0 ;;
        stop|kill) : > "$FAKE_DIR/stopped"; : > "$FAKE_DIR/running"; exit 0 ;;
        *) exit 0 ;;
      esac
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @fake = File.join(@tmp, "fake")
      @events = File.join(@tmp, "events.jsonl")
      @out = File.join(@tmp, "launch.out")
      FileUtils.mkdir_p([@home, @repo, @fake])
      bin = File.join(@fake, "podman")
      File.write(bin, FAKE)
      File.chmod(0o755, bin)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_launch_sessions_stop_and_clean_all_go_through_podman
      launcher = Process.spawn(env, exe, "--headless", "--session-id", "seam-1", "--events", @events, @repo,
                               "--", "true", out: @out, err: @out)
      assert wait_for { File.exist?(File.join(@fake, "started")) }, File.read(@out)
      File.write(File.join(@fake, "running"), "seam-1\n")

      launch = events.find { |e| e["event"] == "launch" }
      record = Session.find("seam-1", home: @home)[1]
      backend = {"name" => "podman", "sandbox" => record["container"], "workspace" => nil}
      assert_equal backend, record["backend"]
      assert_equal backend, launch["backend"]

      out, err, status = Open3.capture3(env, exe, "sessions", @repo)
      assert_equal 0, status.exitstatus, err
      header, row = out.lines
      assert_match(/\AID\s+STATE\s+MODE\s+PROFILE\s+BACKEND\s+AGENT/, header)
      assert_match(/\Aseam-1\s+running\s+-\s+repo\s+podman\s+pi\s/, row)

      out, err, status = Open3.capture3(env, exe, "stop", "seam-1")
      assert_equal 0, status.exitstatus, err
      assert_equal "stopped session seam-1\n", out
      _, launched = Process.wait2(launcher)
      assert_equal 143, launched.exitstatus
      summary = File.read(@out)
      assert_match(/\Adetected profile: repo\nbackend: podman \(rootless\)\n/, summary)
      assert_includes log, "stop --time 5 c0ffee00c0ffee00"
      assert_equal 1, log.count { |l| l.start_with?("run ") }
      assert_equal "stopped", events.last["reason"]

      out, err, status = Open3.capture3(env, exe, "clean", @repo, "--yes")
      assert_equal 0, status.exitstatus, err
      assert_match(/^removed /, out)
      assert_nil Session.find("seam-1", home: @home), "clean pruned the record"
    ensure
      if launcher
        FileUtils.touch(File.join(@fake, "stopped"))
        begin
          Process.wait(launcher)
        rescue Errno::ECHILD
          nil
        end
      end
    end

    private

    def env
      {"HOME" => @home, "FAKE_DIR" => @fake, "PATH" => "#{@fake}:#{ENV.fetch("PATH")}"}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end

    def log
      File.exist?(File.join(@fake, "log")) ? File.readlines(File.join(@fake, "log"), chomp: true) : []
    end

    def events
      File.exist?(@events) ? File.readlines(@events).map { |l| JSON.parse(l) } : []
    end

    def wait_for(seconds = 10)
      (seconds * 20).times do
        return true if yield

        sleep 0.05
      end
      false
    end
  end
end
