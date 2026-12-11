require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"

class Shotgun::ComposeIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def test_in_sandbox_volume_mount_survives_compose
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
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
      sandbox_repo(dir)
      File.write File.join(dir, "compose.yml"), "services: {}\n"
      # Docker-API clients (docker-compose v2, testcontainers) dial DOCKER_HOST
      script = 'curl -sf --unix-socket "${DOCKER_HOST#unix:}" http://d/_ping'
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/OK\z/, out)
    end
  end

  # Nothing but container/healthchecks.sh runs nested healthchecks: without it
  # `up` waits for db to turn healthy forever, and sick never turns unhealthy.
  def test_nested_healthchecks_run_so_service_healthy_releases
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      File.write File.join(dir, "compose.yaml"), <<~YML
        services:
          db:
            image: "docker.io/library/busybox:latest"
            command: ["sleep", "infinity"]
            healthcheck: { test: ["CMD", "true"], interval: 2s, timeout: 2s, retries: 3 }
          app:
            image: "docker.io/library/busybox:latest"
            command: ["sh", "-c", "echo APP_STARTED; sleep infinity"]
            depends_on: { db: { condition: service_healthy } }
          sick:
            image: "docker.io/library/busybox:latest"
            command: ["sleep", "infinity"]
            healthcheck: { test: ["CMD", "false"], interval: 1s, timeout: 2s, retries: 2 }
      YML

      # bounds: the image pull plus a check; two checks a second apart
      script = <<~SH
        timeout -k 5 90 podman-compose up -d || { echo "up failed or hung"; podman ps -a; exit 1; }
        podman logs workspace_app_1
        timeout 20 podman wait --condition=unhealthy workspace_sick_1 || { podman ps -a; exit 1; }
      SH
      # its own bound: a session nothing ends would hang the suite
      out, err, status = Open3.capture3("timeout", "-k", "15", "180", exe, "run", dir, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/APP_STARTED/, out)
    end
  end

  def test_host_path_mount_fails_inside_sandbox
    Dir.mktmpdir do |dir|
      sandbox_repo(dir)
      File.write File.join(dir, "docker-compose.yml"), <<~YML
        services:
          web:
            image: "docker.io/library/busybox:latest"
            command: ["httpd", "-f", "-p", "80"]
            volumes: ["#{SHOTGUN_REAL_HOME}/.ssh:/etc/leak:ro"]
      YML

      # the host path does not exist inside the sandbox: compose must fail to
      # mount it. podman-compose exits 0 regardless, so check nothing is running.
      script = "docker compose up -d; test -n \"$(docker ps -q)\""
      out, err, status = Open3.capture3(exe, "run", dir, "--", "sh", "-c", script)
      refute_equal 0, status.exitstatus, out + err
      assert_match(/no such file or directory/i, out + err)
    end
  end
end
