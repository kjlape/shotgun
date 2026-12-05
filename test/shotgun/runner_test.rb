require_relative "../test_helper"
require "tmpdir"
require "rbconfig"

class Shotgun::RunnerTest < Minitest::Test
  # A fake podman on PATH logs its argv; "run" blocks like a container until
  # "stop" is called, so the signal paths can be driven without real podman.
  FAKE = <<~'SH'
    #!/bin/sh
    echo "$@" >> "$FAKE_LOG"
    case "$1" in
      --version) exit 0 ;;
      run) : > "$FAKE_LOG.started"; while [ ! -e "$FAKE_LOG.stopped" ]; do sleep 0.05; done; exit 0 ;;
      stop) : > "$FAKE_LOG.stopped"; exit 0 ;;
    esac
  SH

  def with_fake_podman
    Dir.mktmpdir do |dir|
      bin = File.join(dir, "podman")
      File.write(bin, FAKE)
      File.chmod(0o755, bin)
      yield dir, File.join(dir, "log"), {"PATH" => "#{dir}:#{ENV["PATH"]}", "FAKE_LOG" => File.join(dir, "log")}
    end
  end

  def spawn_runner(env, argv)
    lib = File.expand_path("../../lib", __dir__)
    script = "require 'shotgun'; exit Shotgun::Runner.run(#{argv.inspect})"
    Process.spawn(env, RbConfig.ruby, "-I", lib, "-e", script, out: File::NULL, err: File::NULL)
  end

  def wait_for(path)
    50.times { return true if File.exist?(path) || sleep(0.1) && false }
    false
  end

  def test_names_the_container_uniquely
    a = Shotgun::Runner.name_container(["podman", "run", "--rm", "img"])
    b = Shotgun::Runner.name_container(["podman", "run", "--rm", "img"])
    assert_match(/\Ashotgun-\h{8}\z/, a[0])
    refute_equal a[0], b[0]
    assert_equal ["podman", "run", "--name", a[0], "--rm", "img"], a[1]
  end

  %w[HUP TERM].each do |sig|
    define_method("test_#{sig.downcase}_stops_the_named_container") do
      with_fake_podman do |_dir, log, env|
        pid = spawn_runner(env, ["podman", "run", "--rm", "img"])
        assert wait_for("#{log}.started"), "fake container never started"
        Process.kill(sig, pid)
        Process.wait(pid)
        lines = File.read(log).lines.map(&:split)
        name = lines.find { |l| l[0] == "run" }[2]
        assert_equal "--name", lines.find { |l| l[0] == "run" }[1]
        assert lines.any? { |l| l[0] == "stop" && l.last == name }, "no podman stop #{name} in #{lines.inspect}"
      end
    end
  end

  def test_normal_exit_does_not_call_stop
    with_fake_podman do |_dir, log, env|
      File.write("#{log}.stopped", "") # fake container exits immediately
      pid = spawn_runner(env, ["podman", "run", "--rm", "img"])
      Process.wait(pid)
      assert_equal 0, $?.exitstatus
      refute File.read(log).lines.any? { |l| l.start_with?("stop") }
    end
  end

  def test_podman_killed_by_a_signal_still_stops_the_container
    with_fake_podman do |dir, log, env|
      pid = spawn_runner(env, ["podman", "run", "--rm", "img"])
      assert wait_for("#{log}.started")
      # kill only the fake `podman run`, as a terminal teardown might
      podman = IO.popen(["pgrep", "-P", pid.to_s], &:read).split.first.to_i
      Process.kill("KILL", podman)
      Process.wait(pid)
      assert File.read(log).lines.any? { |l| l.start_with?("stop") }
    end
  end

  def test_a_given_name_and_cidfile_and_the_teardown_flag
    with_fake_podman do |dir, log, env|
      File.write("#{log}.stopped", "")
      cid = File.join(dir, "cid")
      lib = File.expand_path("../../lib", __dir__)
      script = "require 'shotgun'; info = {}; " \
               "code = Shotgun::Runner.run(%w[podman run --rm img], name: 'shotgun-feed', cidfile: #{cid.inspect}, info: info); " \
               "exit(info[:interrupted] == false ? code : 99)"
      pid = Process.spawn(env, RbConfig.ruby, "-I", lib, "-e", script, out: File::NULL, err: File::NULL)
      Process.wait(pid)
      assert_equal 0, $?.exitstatus
      run = File.read(log).lines.find { |l| l.start_with?("run") }
      assert_equal "run --cidfile #{cid} --name shotgun-feed --rm img\n", run
    end
  end

  def test_names_container_with_the_given_name
    assert_equal ["shotgun-feed", ["podman", "run", "--name", "shotgun-feed", "img"]],
                 Shotgun::Runner.name_container(["podman", "run", "img"], "shotgun-feed")
  end
end
