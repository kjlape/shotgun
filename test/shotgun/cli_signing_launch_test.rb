require_relative "../test_helper"
require_relative "../signing_helper"
require "open3"
require "json"
require "tmpdir"

module Shotgun
  # A signing launch through exe/shotgun: the dry-run summary and the refusals.
  class CliSigningLaunchTest < Minitest::Test
    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      FileUtils.mkdir_p([@home, @repo])
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", @repo, exception: true)
      system(*git, "-C", @repo, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
      pi_sandbox("git = true\nsigning = true\n")
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def pi_sandbox(text) = File.write(File.join(@repo, ".pi-sandbox"), text)

    def exe = File.expand_path("../../exe/shotgun", __dir__)

    def run_cli(*args)
      Open3.capture3({"HOME" => @home, "SHOTGUN_NO_LAUNCH" => "1"}, exe, *args, stdin_data: "")
    end

    def need_keygen
      skip "no ssh-keygen" unless SigningHelper.ssh_keygen?
    end

    def test_dry_run_prints_the_signing_line
      need_keygen
      key = SigningHelper.with_signing_key(@home)
      out, err, st = run_cli("--yolo", @repo, "sh")
      assert_equal 0, st.exitstatus, err
      lines = out.lines.map(&:chomp)
      at = lines.index { |l| l.start_with?("private clone:") }
      assert_equal "signing: #{key.summary(Date.today)}", lines[at + 1]
      assert_match(/egress is open/, lines[at + 2])
    end

    def test_no_key_refuses_with_exit_2_and_no_usage_line
      _, err, st = run_cli("--yolo", @repo, "sh")
      assert_equal 2, st.exitstatus
      assert_match(/^shotgun: .*shotgun signing create/, err)
      refute_match(/usage:/, err)
    end

    def test_headless_expired_key_exits_2_with_a_json_reason_and_exit_event
      need_keygen
      SigningHelper.with_signing_key(@home)
      SigningHelper.write_expired_key(@home)
      events = File.join(@tmp, "events.jsonl")
      _, err, st = run_cli("--headless", "--events", events, @repo, "sh")
      assert_equal 2, st.exitstatus, err
      json = JSON.parse(err.lines.reverse.find { |l| l.start_with?("{") })
      assert_equal "refused", json["headless"]
      assert_equal "signing_key_expired", json["reason"]
      assert_equal (Date.today - 1).iso8601, json["expires"]
      assert_equal 2, json["exit_code"]
      refute_match(/usage:/, err)
      exit_event = File.readlines(events).map { |l| JSON.parse(l) }.find { |e| e["event"] == "exit" }
      assert_equal "refused", exit_event["reason"]
      assert_equal "signing_key_expired", exit_event["refusal"]
      assert_equal json["expires"], exit_event["expires"]
    end

    def test_headless_missing_key_is_2_not_75
      _, err, st = run_cli("--headless", @repo, "sh")
      assert_equal 2, st.exitstatus
      assert_equal "signing_key_missing", JSON.parse(err.lines.reverse.find { |l| l.start_with?("{") })["reason"]
    end

    def test_signing_without_git_exits_2
      pi_sandbox("signing = true\n")
      _, err, st = run_cli("--yolo", @repo, "sh")
      assert_equal 2, st.exitstatus
      assert_match(/signing = true needs git = true/, err)
    end
  end
end
