require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "rbconfig"
require "tmpdir"

module Shotgun
  # Sessions remember the backend that started them (D7), records from
  # before backends read as podman (D8), and stop/kill go back through the
  # recorded backend, refusing one that can't run here (D9, D23).
  class CliSessionBackendTest < Minitest::Test
    FAKE = <<~'SH'
      #!/bin/sh
      echo "$*" >> "$FAKE_DIR/log"
      case "$1" in
        ps)
          id="${4#label=shotgun.session=}"
          grep -qx "$id" "$FAKE_DIR/running" 2>/dev/null && echo c0ffee00c0ffee00
          exit 0 ;;
        stop|kill) : > "$FAKE_DIR/running"; exit 0 ;;
        *) exit 0 ;;
      esac
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @fake = File.join(@tmp, "fake")
      @events = File.join(@tmp, "events.jsonl")
      FileUtils.mkdir_p([@home, @repo, @fake])
      bin = File.join(@fake, "podman")
      File.write(bin, FAKE)
      File.chmod(0o755, bin)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_a_dry_run_records_the_backend_and_the_launch_event_carries_it
      out, err, status = Open3.capture3(dry_env, exe, "--yolo", "--events", @events, @repo, "true")
      assert_equal 0, status.exitstatus, err
      id = out[/^session: (\S+)$/, 1] or flunk(out)
      record = Session.find(id, home: @home)[1]
      assert_equal({"name" => "podman", "sandbox" => record["container"], "workspace" => nil}, record["backend"])
      assert record["container"], "the podman keys stay (D7)"
      assert record["state_volume"]
      launch = events.find { |e| e["event"] == "launch" }
      assert_equal record["backend"], launch["backend"]
    end

    def test_a_git_dry_run_records_the_volume_as_the_workspace
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", @repo, exception: true)
      system(*git, "-C", @repo, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
      out, err, status = Open3.capture3(dry_env, exe, "--yolo", "--git", "--events", @events, @repo, "true")
      assert_equal 0, status.exitstatus, err
      id = out[/^private clone: session (\S+) /, 1] or flunk(out)
      record = Session.find(id, home: @home)[1]
      assert record["volume"]
      assert_equal({"name" => "podman", "sandbox" => record["container"], "workspace" => record["volume"]},
                   record["backend"])
      assert_equal record["backend"], events.find { |e| e["event"] == "launch" }["backend"]
    end

    def test_an_id_redraw_moves_the_workspace_with_the_volume
      dir = Session.dir(@repo, home: @home)
      taken = Session.new_record(@repo, id: "20261205-120000-aaaa", base: "abc")
      Session.claim(dir, taken)
      record = taken.merge("backend" => Backend::Podman.record(sandbox: "shotgun-x", workspace: taken["volume"]))
      claimed = Session.claim(dir, record, suffix: -> { "bbbb" })
      assert_equal "20261205-120000-bbbb", claimed["id"]
      refute_equal taken["volume"], claimed["volume"]
      assert_equal claimed["volume"], claimed["backend"]["workspace"]
      assert_equal "shotgun-x", claimed["backend"]["sandbox"]

      plain = Session.workspace_record(@repo, id: "20261205-120000-aaaa")
                     .merge("backend" => Backend::Podman.record(sandbox: "shotgun-y", workspace: nil))
      Session.claim(dir, plain.merge("id" => "20261205-120000-cccc"))
      renamed = Session.claim(dir, plain.merge("id" => "20261205-120000-cccc"), suffix: -> { "dddd" })
      assert_nil renamed["backend"]["workspace"]
    end

    def test_sessions_lists_the_backend_and_reads_an_old_record_as_podman
      dir = Session.dir(@repo, home: @home)
      Session.claim(dir, Session.workspace_record(@repo, id: "old-1").merge("pid" => dead_pid))
      Session.claim(dir, Session.workspace_record(@repo, id: "new-1")
                                .merge("pid" => dead_pid, "backend" => {"name" => "bwrap"}))
      out, err, status = Open3.capture3(env, exe, "sessions", @repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/\AID +STATE +MODE +PROFILE +BACKEND +AGENT +EXIT +STARTED +REPO$/, out)
      assert_match(/^old-1 +\S+ +- +- +podman +- /, out)
      assert_match(/^new-1 +\S+ +- +- +bwrap +- /, out)

      out, _err, status = Open3.capture3(env, exe, "sessions", @repo, "--json")
      assert_equal 0, status.exitstatus
      refute JSON.parse(out).find { |s| s["id"] == "old-1" }.key?("backend"), "--json prints records as stored"
    end

    def test_stop_and_kill_refuse_a_session_on_a_backend_this_shotgun_lacks
      dir = Session.dir(@repo, home: @home)
      %w[stop kill].each do |mode|
        id = "bw-#{mode}"
        Session.claim(dir, Session.workspace_record(@repo, id: id)
                                  .merge("pid" => dead_pid, "backend" => {"name" => "bwrap"}))
        out, err, status = Open3.capture3(env, exe, mode, id)
        assert_equal 2, status.exitstatus, err
        assert_empty out
        assert_equal "shotgun: session #{id} was started on backend bwrap, which is not available: " \
                     "this shotgun has no backend named bwrap\n", err
        refute File.exist?(File.join(dir, "#{id}.stop")), "no stop request"
        assert_nil Lifecycle.read_exit(dir, id)
      end
      assert_empty log, "no podman ran"
    end

    # D23: a missing engine keeps stop's exit 3, with D9's message
    def test_stop_without_podman_exits_3_and_touches_nothing
      dir = Session.dir(@repo, home: @home)
      Session.claim(dir, Session.workspace_record(@repo, id: "np-1").merge("pid" => dead_pid))
      empty = File.join(@tmp, "empty")
      FileUtils.mkdir_p(empty)
      _out, err, status = Open3.capture3(env.merge("PATH" => empty), RbConfig.ruby, exe, "stop", "np-1")
      assert_equal 3, status.exitstatus, err
      assert_equal "shotgun: session np-1 was started on backend podman, which is not available: " \
                   "podman is not installed\n", err
      refute File.exist?(File.join(dir, "np-1.stop"))
    end

    def test_stop_on_a_podman_record_works_as_before
      dir = Session.dir(@repo, home: @home)
      network = "shotgun-egress-pd"
      Session.claim(dir, Session.workspace_record(@repo, id: "pd-1")
                                .merge("pid" => dead_pid, "egress" => {"network" => network},
                                       "backend" => Backend::Podman.record(sandbox: "shotgun-c", workspace: nil)))
      File.write(File.join(@fake, "running"), "pd-1\n")
      out, err, status = Open3.capture3(env, exe, "stop", "pd-1")
      assert_equal 0, status.exitstatus, err
      assert_equal "stopped session pd-1\n", out
      assert_includes log, "ps -q --filter label=shotgun.session=pd-1"
      assert_includes log, "stop --time 5 c0ffee00c0ffee00"
      assert_includes log, "secret rm shotgun-signing-pd-1"
      assert_includes log, "rm -f --time 0 #{network}"
      assert_includes log, "network rm -f #{network}"
      assert_equal true, Lifecycle.read_exit(dir, "pd-1")["launcher_gone"]
      refute(log.any? { |l| l.include?("--version") }, "stop never probes the engine (D14)")
    end

    private

    def dead_pid
      pid = Process.spawn("true")
      Process.wait(pid)
      pid
    end

    def events
      File.readlines(@events).map { |line| JSON.parse(line) }
    end

    def log
      path = File.join(@fake, "log")
      File.exist?(path) ? File.readlines(path, chomp: true) : []
    end

    def env
      {"HOME" => @home, "FAKE_DIR" => @fake, "PATH" => "#{@fake}:#{ENV.fetch("PATH")}"}
    end

    def dry_env
      env.merge("SHOTGUN_NO_LAUNCH" => "1")
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
