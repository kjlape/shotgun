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
      # busybox httpd: tiny image, fast pull inside the nested engine
      File.write File.join(dir, "app", "index.html"), "hello from sandbox\n"
      File.write File.join(dir, "docker-compose.yml"), <<~YML
        services:
          web:
            image: "docker.io/library/busybox:latest"
            command: ["httpd", "-f", "-p", "80", "-h", "/app"]
            volumes: ["./app:/app"]
            ports: ["8080:80"]
      YML

      # one sandbox for both steps: the nested engine (and its containers) dies
      # with the --rm sandbox. podman-compose exits 0 even when a container
      # fails to start, so the curl is the real assertion.
      script = "docker compose up -d && curl -sf --retry 5 --retry-connrefused http://localhost:8080"
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/hello from sandbox/i, out)
    end
  end

  def test_docker_api_is_served_on_docker_host
    Dir.mktmpdir do |dir|
      File.write File.join(dir, "compose.yml"), "services: {}\n"
      # Docker-API clients (docker-compose v2, testcontainers) dial DOCKER_HOST
      script = 'curl -sf --unix-socket "${DOCKER_HOST#unix:}" http://d/_ping'
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/OK\z/, out)
    end
  end

  def test_host_path_mount_fails_inside_sandbox
    Dir.mktmpdir do |dir|
      File.write File.join(dir, "docker-compose.yml"), <<~YML
        services:
          web:
            image: "docker.io/library/busybox:latest"
            command: ["httpd", "-f", "-p", "80"]
            volumes: ["#{ENV.fetch("HOME")}/.ssh:/etc/leak:ro"]
      YML

      # the host path does not exist inside the sandbox: compose must fail to
      # mount it. podman-compose exits 0 regardless, so check nothing is running.
      script = "docker compose up -d; test -n \"$(docker ps -q)\""
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", script)
      refute_equal 0, status.exitstatus, out + err
      assert_match(/no such file or directory/i, out + err)
    end
  end

  private

  def exe
    File.expand_path("../../exe/shotgun", __dir__)
  end
end
