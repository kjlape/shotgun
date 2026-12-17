require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"

# Resource limits on real sandboxes (rootless podman, cgroups v2): the
# container's cgroup carries them, a memory hog is OOM-killed inside the
# sandbox while the shell that started it lives on, a fork bomb hits the pids
# limit, and a nested compose container is charged to the outer limit.
#
# The sandbox's command (pid 1, a `sh -c`) stands in for the agent. Hogs run
# the way the agent's tool commands do, through `bash -c`, so they carry the
# raised OOM score the launcher gives every bash (Limits::TOOL_OOM_BASH_ENV).
# Without it the kernel can take pid 1: when the hog dies, a process still
# writing (here `head`) can hit the limit again before the hog's memory is
# freed, and the kernel then kills the largest process left.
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
                                   "bash -c 'head -c 512m /dev/zero | tail > /dev/null'; echo hog=$?; echo still here")
    assert_equal 0, status.exitstatus, out + err
    assert_match(/hog=137/, out, "tail was OOM-killed (SIGKILL)")
    assert_match(/still here/, out)
  end

  # What keeps the agent alive: the tool shells every built-in agent uses
  # (pi and Claude Code: bash -c; Codex: dev's shell with -c) and
  # whatever they start get the highest OOM score as they start; the agent
  # (pid 1 here) keeps the score it started with. Under --cap-drop=all and
  # no-new-privileges (the repo profile), since raising a score needs no
  # capability.
  def test_tool_shells_outrank_the_agent_for_the_oom_killer
    probe = 'cat /proc/$$/oom_score_adj'
    out, err, status = run_sandbox([], "echo agent=$(cat /proc/1/oom_score_adj) " \
                                       "bash=$(bash -c '#{probe}') login=$(bash -lc '#{probe}') " \
                                       "dev_shell=$($(getent passwd dev | cut -d: -f7) -c '#{probe}') " \
                                       "child=$(bash -c 'sh -c \"cat /proc/self/oom_score_adj\"')")
    assert_equal 0, status.exitstatus, out + err
    agent = File.read("/proc/self/oom_score_adj").to_i
    assert_match(/^agent=#{agent} bash=1000 login=1000 dev_shell=1000 child=1000$/, out)
  end

  def test_a_fork_bomb_hits_the_pids_limit
    out, err, status = run_sandbox(%w[--pids-limit 32],
                                   "i=0; while [ $i -lt 100 ]; do sleep 3 & i=$((i+1)); done")
    # the shell gives up at the first failed fork; the agent's status passes through
    assert_equal 2, status.exitstatus, out + err
    assert_match(/can't fork|Resource temporarily unavailable/i, out + err)
  end

  # The nested container is the victim, not the agent: it carries the
  # highest OOM score (container/containers.conf), docker run reports its
  # SIGKILL, and the session goes on.
  def test_a_nested_compose_container_is_bounded_by_the_outer_limit
    File.write(File.join(@repo, "compose.yml"), "services: {}\n")
    busybox = "docker run --rm docker.io/library/busybox:latest"
    nested = "#{busybox} sh -c \"head -c 900m /dev/zero | tail > /dev/null\""
    out, err, status = run_sandbox(%w[--memory 512m],
                                   "echo score=$(#{busybox} cat /proc/self/oom_score_adj); " \
                                   "bash -c '#{nested}'; echo nested=$?; cat /sys/fs/cgroup/memory.max; echo still here")
    assert_equal 0, status.exitstatus, out + err
    assert_match(/^score=1000$/, out, "nested containers rank first for the OOM killer")
    assert_match(/^nested=137$/, out, "the nested container was OOM-killed at the outer limit")
    assert_match(/^536870912$/, out)
    assert_match(/^still here$/, out)
  end

  private

  def run_sandbox(flags, script)
    Open3.capture3(exe, "--yolo", *flags, "run", @repo, "--", "sh", "-c", script)
  end
end
