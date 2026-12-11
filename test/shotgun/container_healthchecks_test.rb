require_relative "../test_helper"
require "fileutils"
require "socket"
require "tmpdir"
require "timeout"

# container/healthchecks.sh (the nested engine's healthcheck scheduler) and
# the entrypoint that starts it, run with the host's sh, a fake `podman` on
# PATH and fake conmon processes. compose_integration_test.rb runs the real
# thing.
class Shotgun::ContainerHealthchecksTest < Minitest::Test
  CONTAINER = File.expand_path("../../container", __dir__)

  # `inspect` prints specs/<id>; `healthcheck run` logs, then runs checks/<id>
  PODMAN = <<~'SH'
    #!/bin/sh
    for id; do :; done
    case "$1" in
      info) echo "$FAKE/run" ;;
      inspect) echo "inspect $id" >>"$FAKE/log"; cat "$FAKE/specs/$id" ;;
      healthcheck)
        echo "check $id" >>"$FAKE/log"
        [ ! -e "$FAKE/checks/$id" ] || . "$FAKE/checks/$id" ;;
    esac
  SH

  def setup
    @dir = Dir.mktmpdir
    @pids = []
    %w[bin specs checks].each { |d| FileUtils.mkdir_p(File.join(@dir, d)) }
    executable("podman", PODMAN)
    FileUtils.touch(log_path)
  end

  def teardown
    @pids.each { |pid| stop(pid) }
    FileUtils.rm_rf(@dir)
  end

  def test_checks_each_container_at_its_own_interval_and_a_hung_check_holds_up_only_itself
    container("fast", "running 1000000000 0 [\"CMD\",\"true\"]")
    container("rare", "running 3600000000000 0 [\"CMD\",\"true\"]")
    container("hung", "running 1000000000 0 [\"CMD\",\"true\"]", check: "sleep 60")
    container("startup", "running 3600000000000 1000000000 [\"CMD\",\"true\"]", check: "echo starting; exit 1")
    container("plain", "running 0 0 ")
    container("none", "running 1000000000 0 [\"NONE\"]")
    container("exited", "running 1000000000 0 [\"CMD\",\"true\"]", alive: false)
    start_scheduler

    wait_for { checks("fast") >= 3 && checks("startup") >= 3 }
    assert_equal 1, checks("rare")
    assert_equal 1, checks("hung"), "a running check must not be started again"
    assert_equal 0, checks("plain") + checks("none")
    assert_equal 1, count("inspect plain"), "a container without a healthcheck costs one look"
    assert_equal 0, count("inspect exited")
  end

  def test_checks_a_restarted_container_again_and_stops_checking_an_ended_one
    conmon = container("web", "running 3600000000000 0 [\"CMD\",\"true\"]")
    ended = container("gone", "running 1000000000 0 [\"CMD\",\"true\"]")
    start_scheduler
    wait_for { checks("web") == 1 && checks("gone") >= 1 }

    stop(ended)
    stop(conmon)
    container("web", "running 3600000000000 0 [\"CMD\",\"true\"]")
    wait_for { checks("web") == 2 }
    settled = checks("gone")
    sleep 1.5
    assert_equal settled, checks("gone")
  end

  def test_waits_for_a_starting_container_and_a_busy_engine
    container("web", "created 1000000000 0 [\"CMD\",\"true\"]")
    container("late", nil) # inspect fails
    start_scheduler
    wait_for { count("inspect web") >= 2 && count("inspect late") >= 2 }
    assert_equal 0, checks("web") + checks("late")

    %w[web late].each { |id| File.write(File.join(@dir, "specs", id), "running 1000000000 0 [\"CMD\",\"true\"]\n") }
    wait_for { checks("web") >= 1 && checks("late") >= 1 }
  end

  def test_the_entrypoint_starts_the_scheduler_silently_and_keeps_the_command_s_status
    executable("shotgun-healthchecks", "#!/bin/sh\necho started >>\"$FAKE/log\"\necho noise; echo noise >&2\nexec sleep 3\n")
    UNIXServer.open(File.join(@dir, "sock")) do
      out, status = entrypoint("DOCKER_HOST" => "unix:#{@dir}/sock")
      assert_equal "ran\n", out
      assert_equal 7, status.exitstatus
      wait_for { count("started") == 1 }
    end
  end

  def test_the_entrypoint_starts_nothing_without_the_nested_engine
    executable("shotgun-healthchecks", "#!/bin/sh\necho started >>\"$FAKE/log\"\n")
    out, status = entrypoint("DOCKER_HOST" => nil)
    assert_equal ["ran\n", 7], [out, status.exitstatus]
    sleep 0.3
    assert_equal 0, count("started")
  end

  private

  def log_path = File.join(@dir, "log")
  def count(line) = File.readlines(log_path, chomp: true).count(line)
  def checks(id) = count("check #{id}")
  def env = {"FAKE" => @dir, "PATH" => "#{@dir}/bin:#{ENV.fetch("PATH")}"}

  def executable(name, script)
    path = File.join(@dir, "bin", name)
    File.write(path, script)
    File.chmod(0o755, path)
  end

  def spawn_group(*argv)
    Process.spawn(env, *argv, in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true).tap { |pid| @pids << pid }
  end

  # @return [Integer] the fake conmon's pid; its command line is what marks it
  def container(id, spec, check: nil, alive: true)
    pid = spawn_group("sh", "-c", "sleep 60; :", "conmon", "-c", id)
    stop(pid) unless alive
    userdata = FileUtils.mkdir_p(File.join(@dir, "run", "vfs-containers", id, "userdata")).first
    File.write(File.join(userdata, "conmon.pid"), pid.to_s) # no newline, like conmon's
    File.write(File.join(@dir, "specs", id), "#{spec}\n") if spec
    File.write(File.join(@dir, "checks", id), check) if check
    pid
  end

  def start_scheduler = spawn_group("sh", File.join(CONTAINER, "healthchecks.sh"))

  # returns once the command's output closes, so a scheduler holding on to it
  # would fail the test by timing out
  def entrypoint(extra)
    Timeout.timeout(2) do
      Open3.capture2e(env.merge(extra), "sh", File.join(CONTAINER, "entrypoint.sh"), "sh", "-c", "echo ran; exit 7")
    end
  end

  def stop(pid)
    Process.kill(:KILL, -pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  def wait_for
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
    until yield
      flunk "timed out; log:\n#{File.read(log_path)}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.05
    end
  end
end
