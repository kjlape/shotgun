require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

class Shotgun::RunIntegrationTest < Minitest::Test
  def setup
    skip "set SHOTGUN_INTEGRATION=1 to run integration tests" unless ENV["SHOTGUN_INTEGRATION"]
    skip "podman not installed" unless system("podman", "--version", out: File::NULL, err: File::NULL)
  end

  def test_repo_profile_runs_and_jails
    Dir.mktmpdir do |dir|
      FileUtils.touch File.join(dir, "README.md")

      # container runs, mounts repo, prints
      out, err, status = Open3.capture3(exe, "run", dir, "--", "echo", "hello")
      assert_equal 0, status.exitstatus, err
      assert_match(/hello/, out)

      # repo visible inside
      out, _err, status = Open3.capture3(exe, "run", dir, "--", "test", "-f", "/workspace/README.md")
      assert_equal 0, status.exitstatus

      # host home is NOT visible inside
      out, _err, status = Open3.capture3(exe, "run", dir, "--", "ls", "/home/dev/.ssh")
      refute_equal 0, status.exitstatus

      # named volume exists
      out, _err, _status = Open3.capture3("podman", "volume", "ls", "--format", "{{.Name}}")
      assert_match(/#{Regexp.escape(Shotgun::Slug.state_volume(dir))}/, out)
    end
  end

  private

  def exe
    File.expand_path("../../exe/shotgun", __dir__)
  end
end
