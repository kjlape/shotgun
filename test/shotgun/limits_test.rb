require_relative "../test_helper"
require "tmpdir"
require "open3"

class Shotgun::LimitsTest < Minitest::Test
  GIB = Shotgun::Limits::GIB
  MIB = Shotgun::Limits::MIB
  HOST = Shotgun::Limits::Host.new(memory: 32 * GIB, cpus: 8)

  def test_defaults_are_half_the_memory_three_quarters_of_the_cpus_and_4096_pids
    limits = Shotgun::Limits.defaults(HOST)
    assert_equal 16 * GIB, limits.memory
    assert_equal 6.0, limits.cpus
    assert_equal 4096, limits.pids
    assert_equal({"memory" => "default", "cpus" => "default", "pids" => "default"}, limits.sources)
  end

  def test_defaults_round_memory_down_and_keep_a_floor_on_small_hosts
    assert_equal 15 * GIB, Shotgun::Limits.defaults(Shotgun::Limits::Host.new(memory: 31 * GIB, cpus: 1)).memory
    assert_equal 768 * MIB, Shotgun::Limits.defaults(Shotgun::Limits::Host.new(memory: 1536 * MIB, cpus: 1)).memory
    small = Shotgun::Limits.defaults(Shotgun::Limits::Host.new(memory: 512 * MIB, cpus: 1))
    assert_equal 512 * MIB, small.memory
    assert_equal 1.0, small.cpus, "at least one CPU"
  end

  def test_host_reads_memtotal
    Dir.mktmpdir do |dir|
      path = File.join(dir, "meminfo")
      File.write(path, "MemFree: 1 kB\nMemTotal:       129437792 kB\n")
      host = Shotgun::Limits.host(meminfo: path, cpus: 32)
      assert_equal 129_437_792 * 1024, host.memory
      assert_equal 32, host.cpus
      File.write(path, "nothing\n")
      assert_raises(Shotgun::Error) { Shotgun::Limits.host(meminfo: path) }
    end
  end

  def test_parse_accepts_podman_style_values_and_max
    assert_equal 512 * MIB, Shotgun::Limits.parse("memory", "512m", "x")
    assert_equal 8 * GIB, Shotgun::Limits.parse("memory", "8G", "x")
    assert_equal 100 * MIB, Shotgun::Limits.parse("memory", (100 * MIB).to_s, "x")
    assert_equal 1.5, Shotgun::Limits.parse("cpus", "1.5", "x")
    assert_equal 2.0, Shotgun::Limits.parse("cpus", 2, "x")
    assert_equal 256, Shotgun::Limits.parse("pids", "256", "x")
    %w[memory cpus pids].each { |key| assert_nil Shotgun::Limits.parse(key, "max", "x") }
  end

  def test_parse_refuses_malformed_values
    [["memory", "lots"], ["memory", "1m"], ["memory", "-5g"], ["memory", ""], ["cpus", "0"], ["cpus", "two"],
     ["cpus", "-1"], ["pids", "1.5"], ["pids", "0"]].each do |key, value|
      error = assert_raises(Shotgun::Error, "#{key}=#{value}") { Shotgun::Limits.parse(key, value, "--#{key}") }
      assert_match(/\A--#{key}: /, error.message)
    end
  end

  def test_validate_takes_a_limits_table_and_refuses_max_and_unknown_keys
    assert_equal({"memory" => 4 * GIB, "pids" => 512}, Shotgun::Limits.validate!(memory: "4g", pids: 512))
    error = assert_raises(Shotgun::Error) { Shotgun::Limits.validate!(memory: "max") }
    assert_match(/only lowers limits \(raise one with --memory\)/, error.message)
    assert_raises(Shotgun::Error) { Shotgun::Limits.validate!(disk: "10g") }
    assert_raises(Shotgun::Error) { Shotgun::Limits.validate!("4g") }
  end

  def test_resolve_a_flag_wins_with_any_value
    limits = Shotgun::Limits.resolve(config: {"memory" => 1 * GIB}, flags: {"memory" => "24g", "pids" => "max"},
                                     host: HOST)
    assert_equal 24 * GIB, limits.memory, "the host may raise above the default"
    assert_nil limits.pids, "max lifts it"
    assert_equal "--memory", limits.sources["memory"]
    assert_equal "--pids-limit", limits.sources["pids"]
  end

  def test_resolve_pi_sandbox_can_lower_but_is_capped_above_the_default
    limits = Shotgun::Limits.resolve(config: {"memory" => 2 * GIB, "cpus" => 64.0}, host: HOST)
    assert_equal 2 * GIB, limits.memory
    assert_equal ".pi-sandbox", limits.sources["memory"]
    assert_equal 6.0, limits.cpus, "capped to the default"
    assert_equal "default", limits.sources["cpus"]
    assert_equal({"cpus" => 64.0}, limits.capped)
  end

  def test_resolve_refuses_more_cpus_than_the_host_has
    error = assert_raises(Shotgun::Error) { Shotgun::Limits.resolve(flags: {"cpus" => "9"}, host: HOST) }
    assert_match(/--cpus: 9 CPUs asked, the host has 8/, error.message)
  end

  def test_args_set_memory_without_extra_swap_cpus_and_pids
    limits = Shotgun::Limits.defaults(HOST)
    assert_equal ["--memory", "16g", "--memory-swap", "16g", "--cpus", "6", "--pids-limit", "4096", *TOOL_OOM],
                 Shotgun::Limits.args(limits)
    lifted = Shotgun::Limits.resolve(flags: {"memory" => "max", "cpus" => "max", "pids" => "max"}, host: HOST)
    assert_equal ["--pids-limit", "-1", *TOOL_OOM], Shotgun::Limits.args(lifted),
                 "podman's own pids default would apply otherwise"
    assert_equal [], Shotgun::Limits.args(nil)
  end

  TOOL_OOM = ["-e", "BASH_ENV=#{Shotgun::Limits::TOOL_OOM_BASH_ENV}"].freeze

  # The agent's tool commands outrank the agent for the OOM killer: every
  # bash the sandbox starts raises its own score as it starts, before it runs
  # anything, while sh (which starts the agent) never reads BASH_ENV.
  def test_bash_env_raises_each_bash_s_oom_score_and_sh_ignores_it
    skip "needs bash and /proc" unless system("bash", "-c", "test -w /proc/self/oom_score_adj")
    env = {"BASH_ENV" => Shotgun::Limits::TOOL_OOM_BASH_ENV}
    out, status = Open3.capture2(env, "bash", "-c", "cat /proc/$$/oom_score_adj; bash -lc 'cat /proc/$$/oom_score_adj'")
    assert status.success?
    assert_equal "1000\n1000\n", out, "bash -c and bash -lc both raise their score"
    out, = Open3.capture2(env, "sh", "-c", "cat /proc/$$/oom_score_adj")
    assert_equal File.read("/proc/self/oom_score_adj"), out, "sh leaves the score alone"
  end

  # In a new pid namespace under the outer /proc (an agent's own sandbox),
  # $$ doesn't name the shell; the raise must still land on it.
  def test_bash_env_raises_the_score_in_a_pid_namespace_without_its_own_proc
    skip "needs unshare" unless system("unshare", "--user", "--pid", "--fork", "true", err: File::NULL)
    env = {"BASH_ENV" => Shotgun::Limits::TOOL_OOM_BASH_ENV}
    out, status = Open3.capture2(env, "unshare", "--user", "--pid", "--fork",
                                 "bash", "-c", "echo $$; cat /proc/self/oom_score_adj")
    assert status.success?
    assert_equal "1\n1000\n", out
  end

  def test_summary_line_names_sources_and_caps
    assert_equal "limits: memory 16g (no swap), cpus 6, pids 4096 (defaults)",
                 Shotgun::Limits.summary_line(Shotgun::Limits.defaults(HOST))
    limits = Shotgun::Limits.resolve(config: {"memory" => 64 * GIB}, flags: {"cpus" => "1.5", "pids" => "max"},
                                     host: HOST)
    assert_equal "limits: memory 16g (no swap), cpus 1.5, pids unlimited (cpus from --cpus; pids from --pids-limit; " \
                 ".pi-sandbox memory 64g capped to the default (raise it with --memory))",
                 Shotgun::Limits.summary_line(limits)
  end

  def test_to_h_for_the_record
    limits = Shotgun::Limits.resolve(flags: {"memory" => "max"}, host: HOST)
    assert_equal({"memory" => nil, "memory_bytes" => nil, "cpus" => 6.0, "pids" => 4096,
                  "sources" => {"memory" => "--memory", "cpus" => "default", "pids" => "default"}, "capped" => {}},
                 Shotgun::Limits.to_h(limits))
  end
end
