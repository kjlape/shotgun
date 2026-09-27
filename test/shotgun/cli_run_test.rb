require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  class CliRunTest < Minitest::Test
    FIXTURES = File.expand_path("../fixtures", __dir__)

    def test_run_subcommand_prints_summary_like_default
      out, err, status = Open3.capture3(no_launch_env, exe, "run", File.join(FIXTURES, "plain-repo"), "--", "echo", "hi")
      assert_equal 0, status.exitstatus, err
      assert_match(/detected profile: repo/, out)
      assert_match(/approvals: off/, out)
      # argv passed with -- reaches the plan
      refute_match(/not supported yet/, err)
    end

    def test_run_refuses_unsupported_profile
      Dir.mktmpdir do |dir|
        # force an unsupported profile via override
        File.write File.join(dir, ".pi-sandbox"), 'profile = "bogus"'
        _out, err, status = Open3.capture3(no_launch_env, exe, "run", dir)
        assert_equal 2, status.exitstatus
        assert_match(/unknown profile/, err)
      end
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