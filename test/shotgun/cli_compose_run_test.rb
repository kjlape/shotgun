require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  class CliComposeRunTest < Minitest::Test
    def test_run_prints_compose_profile_and_nested_engine_line
      Dir.mktmpdir do |dir|
        FileUtils.touch File.join(dir, "docker-compose.yml")
        out, _err, _status = Open3.capture3(exe, "run", dir)
        assert_match(/detected profile: compose/, out)
        assert_match(/nested engine: podman \(in-sandbox\)/, out)
      end
    end

    private

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end