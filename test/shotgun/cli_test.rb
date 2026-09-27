require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  class CliTest < Minitest::Test
    def test_detect_prints_compose_profile
      in_tmp_repo do |dir|
        FileUtils.touch File.join(dir, "docker-compose.yml")
        out, err, status = Open3.capture3(exe, "detect", dir)
        assert_equal 0, status.exitstatus, err
        assert_equal "compose\n", out
      end
    end

    def test_detect_prints_repo_profile
      in_tmp_repo do |dir|
        out, err, status = Open3.capture3(exe, "detect", dir)
        assert_equal 0, status.exitstatus, err
        assert_equal "repo\n", out
      end
    end

    def test_detect_missing_directory_exits_nonzero
      out, err, status = Open3.capture3(exe, "detect", "/nonexistent/nope")
      refute_equal 0, status.exitstatus
      assert_empty out
      refute_empty err
    end

    private

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end

    def in_tmp_repo
      Dir.mktmpdir do |dir|
        FileUtils.touch File.join(dir, "README.md")
        yield dir
      end
    end
  end
end
