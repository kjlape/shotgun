require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

class Shotgun::ComposeIntegrationTest < Minitest::Test
  def setup
    skip "set SHOTGUN_INTEGRATION=1 to run integration tests" unless ENV["SHOTGUN_INTEGRATION"]
    skip "podman not installed" unless system("podman", "--version", out: File::NULL, err: File::NULL)
  end

  def test_in_sandbox_volume_mount_survives_compose
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p File.join(dir, "app")
      File.write File.join(dir, "docker-compose.yml"), <<~YML
        services:
          web:
            image: "docker.io/library/nginx:alpine"
            volumes: ["./app:/app"]
            ports: ["8080:80"]
      YML

      out, err, status = Open3.capture3(exe, "run", dir, "--", "docker", "compose", "up", "-d")
      assert_equal 0, status.exitstatus, err

      out, _err, status = Open3.capture3(exe, "run", dir, "--", "curl", "-sf", "http://localhost:8080")
      assert_equal 0, status.exitstatus
      assert_match(/nginx/i, out)
    end
  end

  def test_host_path_mount_fails_inside_sandbox
    Dir.mktmpdir do |dir|
      File.write File.join(dir, "docker-compose.yml"), <<~YML
        services:
          web:
            image: "docker.io/library/nginx:alpine"
            volumes: ["#{ENV.fetch("HOME")}/.ssh:/etc/leak:ro"]
      YML

      out, err, status = Open3.capture3(exe, "run", dir, "--", "docker", "compose", "up", "-d")
      # the host path does not exist inside the sandbox: compose must fail to mount it
      refute_equal 0, status.exitstatus
    end
  end

  private

  def exe
    File.expand_path("../../exe/shotgun", __dir__)
  end
end
