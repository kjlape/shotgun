require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  class CliOverrideTest < Minitest::Test
    def test_override_pin_wins_over_detection
      Dir.mktmpdir do |dir|
        File.write File.join(dir, ".pi-sandbox"), 'profile = "compose"'
        out, err, status = Open3.capture3(exe, "detect", dir)
        assert_equal 0, status.exitstatus, err
        assert_equal "compose\n", out
      end
    end

    def test_invalid_override_exits_2_with_reason
      Dir.mktmpdir do |dir|
        File.write File.join(dir, ".pi-sandbox"), 'memory = "4g"'
        out, err, status = Open3.capture3(exe, "detect", "--paths", dir)
        assert_equal 2, status.exitstatus
        assert_empty out
        assert_match(/memory/, err)
      end
    end

    def test_paths_flag_prints_resolved_whitelist
      Dir.mktmpdir do |dir|
        FileUtils.touch File.join(dir, "Gemfile")
        File.write File.join(dir, ".pi-sandbox"), 'paths = ["tmp/"]'
        out, err, status = Open3.capture3(exe, "detect", "--paths", dir)
        assert_equal 0, status.exitstatus, err
        lines = out.split("\n")
        assert_equal "paths:", lines[1]
        assert_equal File.join(File.expand_path(dir), "tmp"), lines[2]
      end
    end

    private

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
