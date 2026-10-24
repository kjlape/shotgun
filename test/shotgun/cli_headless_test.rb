require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  # Headless launch (--headless): anything that would prompt aborts with exit
  # 75 and a JSON reason; nothing unattended widens the sandbox.
  class CliHeadlessTest < Minitest::Test
    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @store = File.join(@home, ".config", "shotgun", "approvals.json")
      FileUtils.mkdir_p(File.join(@home, ".bundle"))
      FileUtils.mkdir_p(@repo)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def pi_sandbox(text)
      File.write(File.join(@repo, ".pi-sandbox"), text)
    end

    def reason_line(err)
      JSON.parse(err.lines.reverse.find { |l| l.start_with?("{") })
    end

    def test_pinned_non_detected_profile_aborts_with_the_dedicated_code
      pi_sandbox(%(profile = "compose"\n))
      [["--headless", @repo], ["run", "--headless", @repo]].each do |args|
        out, err, status = Open3.capture3(env, exe, *args)
        assert_equal 75, status.exitstatus, err
        assert_empty out
        assert_match(/profile: compose \(pinned; detected: repo\)/, err)
        refute_match(/would run/, err)
        info = reason_line(err)
        assert_equal "approval_required", info["headless"]
        assert_equal "request_not_approved", info["reason"]
        assert_equal @repo, info["repo"]
        assert_equal 75, info["exit_code"]
        assert(info["requests"].any? { |l| l.include?("profile: compose") })
      end
      refute File.exist?(@store), "an aborted launch saves nothing"
    end

    def test_home_path_aborts
      pi_sandbox(%(paths = ["~/.bundle"]\n))
      _out, err, status = Open3.capture3(env, exe, "--headless", @repo)
      assert_equal 75, status.exitstatus, err
      assert_match(%r{mount read/write: ~/\.bundle}, err)
      assert_equal "request_not_approved", reason_line(err)["reason"]
      refute File.exist?(@store)
    end

    def test_a_tty_does_not_make_headless_ask_or_default_yes
      pi_sandbox(%(profile = "compose"\n))
      Open3.popen3(env, exe, "--headless", @repo) do |stdin, stdout, stderr, wait|
        stdin.puts "y"
        stdin.close
        stdout.read
        assert_equal 75, wait.value.exitstatus, stderr.read
      end
      refute File.exist?(@store)
    end

    def test_widened_detected_profile_aborts_headless
      File.write(@store.tap { |s| FileUtils.mkdir_p(File.dirname(s)) },
                 JSON.generate(@repo => {"launched_profile" => "repo"}))
      File.write(File.join(@repo, "compose.yml"), "services: {}\n")
      _out, err, status = Open3.capture3(env, exe, "--headless", @repo)
      assert_equal 75, status.exitstatus, err
      assert_match(/profile: repo → compose/, err)
      assert_equal "profile_change_not_approved", reason_line(err)["reason"]
      assert_equal "repo", JSON.parse(File.read(@store))[@repo]["launched_profile"], "not recorded"
    end

    def test_yolo_with_headless_is_rejected_in_either_order
      pi_sandbox(%(profile = "compose"\n))
      [["--yolo", "--headless", @repo], ["--headless", "--yolo", @repo],
       ["run", "--headless", "--yolo", @repo], ["run", "--headless", @repo, "--", "x"].tap { |a| a.insert(2, "--yolo") }].each do |args|
        out, err, status = Open3.capture3(env, exe, *args)
        assert_equal 2, status.exitstatus, args.inspect
        assert_empty out
        assert_match(/--yolo cannot be combined with --headless/, err)
        refute_match(/would run/, err)
      end
    end

    def test_fully_approved_launch_proceeds
      pi_sandbox(%(profile = "compose"\npaths = ["~/.bundle"]\n))
      FileUtils.mkdir_p(File.dirname(@store))
      File.write(@store, JSON.generate(@repo => {"profile" => "compose",
                                                 "paths" => [["~/.bundle", File.join(@home, ".bundle")]]}))
      out, err, status = Open3.capture3(env, exe, "--headless", @repo, "echo", "hi")
      assert_equal 0, status.exitstatus, err
      assert_match(/detected profile: compose/, out)
      assert_match(/would run: .* echo hi$/, err)
    end

    def test_plain_repo_proceeds_headless
      _out, err, status = Open3.capture3(env, exe, "--headless", @repo)
      assert_equal 0, status.exitstatus, err
    end

    def test_agent_widening_an_approved_repo_aborts_instead_of_launching
      pi_sandbox(%(profile = "compose"\n))
      FileUtils.mkdir_p(File.dirname(@store))
      File.write(@store, JSON.generate(@repo => {"profile" => "compose", "paths" => []}))
      _out, err, status = Open3.capture3(env, exe, "--headless", @repo)
      assert_equal 0, status.exitstatus, err
      pi_sandbox(%(profile = "gui-compose"\npaths = ["~/.bundle"]\n))
      _out, err, status = Open3.capture3(env, exe, "--headless", @repo)
      assert_equal 75, status.exitstatus, err
      stored = JSON.parse(File.read(@store))[@repo]
      assert_equal [], stored["paths"], "the approval is never rewritten headless"
      assert_equal "compose", stored["profile"]
    end

    def test_flag_is_documented_in_usage
      out, = Open3.capture3(env, exe, "--help")
      assert_match(/--yolo\|--headless/, out)
    end

    private

    def env
      {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => @home,
       "WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000"}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
