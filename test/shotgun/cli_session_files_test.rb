require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  # A session's own host files through the CLI (Paths.session_files): the
  # writable overlay over the repo's .claude/settings.local.json and the
  # filtered copy of ~/.claude/settings.json exist while the container runs
  # and are gone afterwards. A fake podman plays the sandbox: on `run` it
  # lists the session's files dir and writes through the overlay's bind.
  class CliSessionFilesTest < Minitest::Test
    FAKE = <<~'SH'
      #!/bin/sh
      case "$1" in
        run)
          for a in "$@"; do
            case "$a" in
              *:/workspace/.claude/settings.local.json:z)
                f="${a%%:*}"
                ls -la "$(dirname "$f")" > "$FAKE_DIR/files"
                cp "$f" "$FAKE_DIR/overlay"
                echo '{"enabledMcpjsonServers":["x"]}' > "$f" ;;
              *:/home/dev/.claude/settings.json:ro,z) cp "${a%%:*}" "$FAKE_DIR/settings" ;;
            esac
          done
          exit "${FAKE_STATUS:-0}" ;;
        *) exit 0 ;;
      esac
    SH
    LOCAL = %({"env":{"LEAK_CANARY":"host-secret"}})

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @fake = File.join(@tmp, "fake")
      FileUtils.mkdir_p([@fake, File.join(@home, ".claude"), File.join(@repo, ".claude")])
      File.write(File.join(@fake, "podman"), FAKE, perm: 0o755)
      File.write(File.join(@repo, ".claude", "settings.local.json"), LOCAL)
      File.write(File.join(@home, ".claude", "settings.json"),
                 %({"model":"opus","env":{"HOST_CANARY":"operator-token"},"apiKeyHelper":"echo host-helper"}))
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_they_exist_for_the_session_only_and_hold_no_secret
      [0, 7].each do |code|
        events = File.join(@tmp, "events-#{code}")
        out, err, status = launch({"FAKE_STATUS" => code.to_s}, "--session-id", "s-#{code}", "--events", events)
        assert_equal code, status.exitstatus, err
        assert_equal "{}\n", File.read(File.join(@fake, "overlay"))
        assert_equal({"model" => "opus"}, JSON.parse(File.read(File.join(@fake, "settings"))))
        assert_match(/^-rw------- .* claude-settings\.json$/, File.read(File.join(@fake, "files")))
        assert_match(/^-rw------- .* mask-[0-9a-f]{16}\.json$/, File.read(File.join(@fake, "files")))
        assert_equal LOCAL, File.read(File.join(@repo, ".claude", "settings.local.json"))
        assert_empty Dir.children(files_root), "gone with the session"
        refute_match(/operator-token|host-helper|host-secret/, out + err + File.read(events))
        launched = File.readlines(events).map { |l| JSON.parse(l) }.find { |e| e["event"] == "launch" }
        assert_equal [".claude/settings.local.json"], launched["masked_paths"]
        targets = launched["mounts"].map { |m| m["target"] }
        refute_includes targets, "/workspace/.claude/settings.local.json", "overlays are counted, not listed"
        assert_includes targets, "/home/dev/.claude/settings.json"
      end
    end

    def test_a_launch_that_cannot_make_them_fails_and_runs_nothing
      FileUtils.mkdir_p([File.dirname(files_root), File.join(@tmp, "elsewhere")])
      File.symlink(File.join(@tmp, "elsewhere"), files_root)
      _out, err, status = launch
      assert_equal 3, status.exitstatus, err
      assert_match(/session files: refusing .*symlink/, err)
      refute File.exist?(File.join(@fake, "overlay"))
      assert_empty Dir.children(File.join(@tmp, "elsewhere"))
    end

    # a SIGKILLed launcher's leftovers: `shotgun stop` and `shotgun clean`
    # each remove them
    def test_stop_and_clean_remove_a_killed_launchers_files
      gone = Process.spawn("true").tap { |pid| Process.wait(pid) }
      %w[k-1 k-2].each do |id|
        record = Session.workspace_record(@repo, id: id).merge("pid" => gone)
        Session.claim(Session.dir(@repo, home: @home), record)
        FileUtils.mkdir_p(File.join(files_root, id))
      end
      out, status = Open3.capture2e(env, exe, "stop", "k-1")
      assert status.success?, out
      assert_equal ["k-2"], Dir.children(files_root)
      out, status = Open3.capture2e(env, exe, "clean", @repo, "--yes")
      assert status.success?, out
      assert_includes out, "removed session files dir k-2"
      assert_empty Dir.children(files_root)
    end

    private

    def launch(extra = {}, *flags)
      Open3.capture3(env.merge(extra), exe, "--headless", "--agent", "claude", *flags, @repo, "--", "true")
    end

    def files_root
      File.join(@home, Paths::SESSION_FILES_ROOT)
    end

    def env
      {"HOME" => @home, "PATH" => "#{@fake}:#{ENV.fetch("PATH")}", "FAKE_DIR" => @fake}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
