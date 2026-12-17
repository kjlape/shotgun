require_relative "../test_helper"
require "minitest/mock"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  # --allow-backends: a supervisor refuses a launch unless its backend is in
  # the set (D16). Repeats intersect, an unknown name is a usage error.
  class CliAllowBackendsTest < Minitest::Test
    FIXTURES = File.expand_path("../fixtures", __dir__)
    PLAIN = File.join(FIXTURES, "plain-repo")

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @events = File.join(@tmp, "events.jsonl")
      FileUtils.mkdir_p(@home)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_allowing_podman_dry_runs_the_same_argv_as_no_flag
      runs = [[], ["--allow-backends", "podman"], ["--allow-backends=podman", "--allow-backends", "podman"]]
             .map do |flags|
        out, err, status = Open3.capture3(dry_env, exe, *flags, PLAIN, "sh")
        assert_equal 0, status.exitstatus, err
        would_run = err.lines.grep(/would run:/)
        assert_equal 1, would_run.size, err
        id = out[/^session: (\S+)$/, 1] or flunk(out)
        [out.gsub(id, "ID"), would_run.first.gsub(id, "ID")]
      end
      assert_equal 1, runs.uniq.size, "the flag changes nothing podman runs"
    end

    def test_an_unknown_backend_is_a_usage_error
      _out, err, status = Open3.capture3(dry_env, exe, "--allow-backends", "bwrap", "--events", @events, PLAIN)
      assert_equal 2, status.exitstatus
      assert err.start_with?(%(shotgun: --allow-backends: unknown backend "bwrap" (expected one of: podman)\n)), err
      assert_match(/^usage: .*--allow-backends <b,…>/, err)
      assert_empty Dir.glob(File.join(Session.dir(PLAIN, home: @home), "*.json")), "no session record"
      refute File.exist?(File.join(@home, Approval::STORE)), "no approval asked or stored"
      exit_event = events.find { |e| e["event"] == "exit" }
      assert_equal "refused", exit_event["reason"]
      assert_equal 2, exit_event["exit_code"]
      refute exit_event.key?("refusal")
    end

    def test_help_names_the_flag
      out, _err, status = Open3.capture3(env, exe, "--help")
      assert_equal 0, status.exitstatus
      assert_includes out, "  --allow-backends <b,…>    refuse the launch unless its backend is one of these (podman); " \
                           "only restricts"
    end

    def test_allowed_parses_and_intersects
      assert_nil Backend.allowed([])
      assert_nil Backend.allowed(nil)
      assert_equal ["podman"], Backend.allowed(["podman"])
      assert_equal ["podman"], Backend.allowed(["podman", " podman "])
      two = {"podman" => Backend::Podman, "other" => Module.new}
      Backend.stub(:registry, two) do
        assert_equal %w[podman other], Backend.allowed(["other,podman"])
        assert_equal ["other"], Backend.allowed(["podman,other", "other"])
        error = assert_raises(Error) { Backend.allowed(["podman", "other"]) }
        assert_equal "--allow-backends: the flags given allow no backend at all", error.message
      end
    end

    def test_allowed_rejects_unknown_and_empty_names
      error = assert_raises(Error) { Backend.allowed(["podman,bwrap"]) }
      assert_equal %(--allow-backends: unknown backend "bwrap" (expected one of: podman)), error.message
      [[""], ["podman,"]].each do |values|
        error = assert_raises(Error) { Backend.allowed(values) }
        assert_equal "--allow-backends needs a comma-separated list of: podman", error.message, values.inspect
      end
    end

    def test_restrict_refuses_a_backend_outside_the_set
      assert_nil Backend.restrict!(Backend::Podman, nil)
      assert_nil Backend.restrict!(Backend::Podman, ["podman"])
      error = assert_raises(Refused) { Backend.restrict!(Backend::Podman, ["other"]) }
      assert_equal "backend podman is not allowed by --allow-backends other; not launching", error.message
      assert_equal({"refusal" => "backend_not_allowed", "backend" => "podman", "allowed_backends" => ["other"]},
                   error.fields)
    end

    private

    def events
      File.readlines(@events).map { |line| JSON.parse(line) }
    end

    def env
      {"HOME" => @home}
    end

    def dry_env
      env.merge("SHOTGUN_NO_LAUNCH" => "1")
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
