require_relative "../test_helper"
require "fileutils"
require "open3"
require "tmpdir"

module Shotgun
  class CliFinalTest < Minitest::Test
    FIXTURES = File.expand_path("../fixtures", __dir__)

    def test_pitch_transcript_reproduces
      # scratch HOME so the machine's real agent config (~/.pi, ~/.agents)
      # never leaks into the expected transcript (Harness.forwarding)
      Dir.mktmpdir do |tmp|
        home = File.join(tmp, "home")
        FileUtils.mkdir_p(home)
        out, err, status = Open3.capture3(no_launch_env.merge("HOME" => home), exe, "--session-id", "transcript",
                                          File.join(FIXTURES, "plain-repo"))
      # runner fails without podman → runtime exit 3, but transcript must be exact first
      assert_equal <<~EXPECTED, out
        detected profile: repo
        backend: podman (rootless)
        session: transcript
        mounting: #{File.expand_path(File.join(FIXTURES, "plain-repo"))} → /workspace
        egress: open (unrestricted; --egress or .pi-sandbox [egress] policy = "allowlist" limits it)
        #{Shotgun::Limits.summary_line(Shotgun::Limits.resolve)}
        agent state: #{Shotgun::Slug.state_volume(File.expand_path(File.join(FIXTURES, "plain-repo")))}
        approvals: off
        launching agent…
      EXPECTED
      assert_equal 0, status.exitstatus, err # SHOTGUN_NO_LAUNCH dry-run
      end
    end

    def test_bad_override_exits_2_with_parser_message
      out, err, status = Open3.capture3(no_launch_env, exe, File.join(FIXTURES, "bad-override"))
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(/memory/, err)
    end

    def test_duplicate_key_override_exits_2_with_parser_message
      out, err, status = Open3.capture3(no_launch_env, exe, File.join(FIXTURES, "duplicate-key-override"))
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(/\Ashotgun: .*profile/, err)
      refute_match(/ValueOverwriteError/, err)
    end

    def no_launch_env
      {"SHOTGUN_NO_LAUNCH" => "1"}
    end

    private

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
