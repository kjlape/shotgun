require_relative "../test_helper"
require "open3"

module Shotgun
  class CliFinalTest < Minitest::Test
    FIXTURES = File.expand_path("../fixtures", __dir__)

    def test_pitch_transcript_reproduces
      out, err, status = Open3.capture3(exe, File.join(FIXTURES, "plain-repo"))
      # runner fails without podman → runtime exit 3, but transcript must be exact first
      assert_equal <<~EXPECTED, out
        detected profile: repo
        mounting: #{File.expand_path(File.join(FIXTURES, "plain-repo"))} → /workspace
        agent state: #{Shotgun::Slug.state_volume(File.expand_path(File.join(FIXTURES, "plain-repo")))}
        approvals: off
        launching agent…
      EXPECTED
      refute_equal 0, status.exitstatus # podman missing → 3; podman failing → its exit code propagates
      assert([3, 125].include?(status.exitstatus) || status.exitstatus != 0)
    end

    def test_bad_override_exits_2_with_parser_message
      out, err, status = Open3.capture3(exe, File.join(FIXTURES, "bad-override"))
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(/memory/, err)
    end

    private

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
