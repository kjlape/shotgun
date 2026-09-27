require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  class CliRunTest < Minitest::Test
    def test_run_refuses_compose_profile
      Dir.mktmpdir do |dir|
        FileUtils.touch File.join(dir, "docker-compose.yml")
        out, err, status = Open3.capture3(exe, "run", dir)
        refute_equal 0, status.exitstatus
        assert_match(/profile compose not supported yet/, err)
      end
    end

    private

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
