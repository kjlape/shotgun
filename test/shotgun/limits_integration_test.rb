require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"

# Resource limits on real sandboxes (rootless podman, cgroups v2): the
# container's cgroup carries them, a memory hog is OOM-killed inside the
# sandbox while the shell that started it lives on, a fork bomb hits the pids
# limit, and a nested compose container is charged to the outer limit.
class Shotgun::LimitsIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def setup
    super
    @tmp = File.realpath(Dir.mktmpdir)
    @repo = sandbox_repo(File.join(@tmp, "repo"))
    FileUtils.mkdir_p(@repo)
  end

  def teardown
    super
    FileUtils.rm_rf(@tmp) if @tmp
  end

  def test_the_sandbox_cgroup_carries_the_limits
    out, err, status = run_sandbox(%w[--memory 256m --cpus 1 --pids-limit 64],
                                   "cd /sys/fs/cgroup && echo $(cat memory.max memory.swap.max cpu.max pids.max)")
    assert_equal 0, status.exitstatus, out + err
    assert_match(/^268435456 0 100000 100000 64$/, out)
  end

  def test_the_defaults_apply_without_flags
    out, err, status = run_sandbox([], "cat /sys/fs/cgroup/pids.max /sys/fs/cgroup/memory.max")
    assert_equal 0, status.exitstatus, out + err
    defaults = Shotgun::Limits.defaults(Shotgun::Limits.host)
    assert_match(/^4096\n#{defaults.memory}$/, out)
  end

  def test_a_memory_hog_is_killed_inside_the_sandbox_and_the_session_goes_on
    out, err, status = run_sandbox(%w[--memory 128m],
                                   "head -c 512m /dev/zero | tail > /dev/null; echo hog=$?; echo still here")
    assert_equal 0, status.exitstatus, out + err
    assert_match(/hog=137/, out, "tail was OOM-killed (SIGKILL)")
    assert_match(/still here/, out)
  end

  def test_a_fork_bomb_hits_the_pids_limit
    out, err, status = run_sandbox(%w[--pids-limit 32],
                                   "i=0; while [ $i -lt 100 ]; do sleep 3 & i=$((i+1)); done")
    # the shell gives up at the first failed fork; the agent's status passes through
    assert_equal 2, status.exitstatus, out + err
    assert_match(/can't fork|Resource temporarily unavailable/i, out + err)
  end

  def test_a_nested_compose_container_is_bounded_by_the_outer_limit
    File.write(File.join(@repo, "compose.yml"), "services: {}\n")
    nested = 'docker run --rm docker.io/library/busybox:latest sh -c "head -c 900m /dev/zero | tail > /dev/null"'
    out, err, status = run_sandbox(%w[--memory 512m], "#{nested}; echo nested=$?; cat /sys/fs/cgroup/memory.max")
    assert_equal 0, status.exitstatus, out + err
    assert_match(/^nested=137$/, out, "the nested container was OOM-killed at the outer limit")
    assert_match(/^536870912$/, out)
  end

  private

  def run_sandbox(flags, script)
    Open3.capture3(exe, "--yolo", *flags, "run", @repo, "--", "sh", "-c", script)
  end
end
