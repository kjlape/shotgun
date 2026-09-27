require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

class Shotgun::GuiIntegrationTest < Minitest::Test
  def setup
    skip "set SHOTGUN_INTEGRATION=1 to run integration tests" unless ENV["SHOTGUN_INTEGRATION"]
    skip "podman not installed" unless system("podman", "--version", out: File::NULL, err: File::NULL)
  end

  def test_gui_client_runs_and_sees_only_fixture
    Dir.mktmpdir do |dir|
      FileUtils.touch File.join(dir, "README.md")
      # sibling repo must be invisible
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", "ls /workspace && ! ls /workspace/../otherrepo 2>/dev/null")
      assert_equal 0, status.exitstatus, err
      assert_match(/README\.md/, out)
      refute_match(/otherrepo/, out)
    end
  end

  private

  def exe
    File.expand_path("../../exe/shotgun", __dir__)
  end
end
