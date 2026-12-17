require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "rbconfig"
require "tmpdir"

module Shotgun
  # --backend: the host picks the sandbox backend; the summary names it, an
  # unknown name is refused, and a host without the backend fails before
  # anything is asked or written.
  class CliBackendTest < Minitest::Test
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

    def test_summary_names_the_backend_with_or_without_the_flag
      runs = [[], ["--backend", "podman"], ["--backend=podman"]].map do |flags|
        out, err, status = Open3.capture3(dry_env, exe, *flags, PLAIN, "sh")
        assert_equal 0, status.exitstatus, err
        assert_equal "backend: podman (rootless)", out.lines[1]&.chomp, flags.inspect
        would_run = err.lines.grep(/would run:/)
        assert_equal 1, would_run.size, err
        # each run draws a fresh session id; everything else must match
        id = out[/^session: (\S+)$/, 1] or flunk(out)
        would_run.first.gsub(id, "ID")
      end
      assert_equal 1, runs.uniq.size, "the flag changes nothing podman runs"
    end

    def test_unknown_backend_is_refused
      _out, err, status = Open3.capture3(env, exe, "--backend", "bwrap", "--events", @events, PLAIN)
      assert_equal 2, status.exitstatus
      assert err.start_with?(%(shotgun: unknown backend "bwrap" (available: podman)\n)), err
      assert_match(/^usage: /, err)
      assert_no_record(PLAIN)
      exit_event = events.find { |e| e["event"] == "exit" }
      assert_equal "refused", exit_event["reason"]
      assert_equal 2, exit_event["exit_code"]
    end

    def test_a_host_without_podman_fails_before_any_prompt_or_record
      repo = File.join(@tmp, "repo")
      FileUtils.mkdir_p(repo)
      File.write(File.join(repo, ".env"), "SECRET=1\n")
      File.write(File.join(repo, ".pi-sandbox"), %(unmask = [".env"]\n))
      # the repo needs approval: a headless dry run stops for it
      _out, err, status = Open3.capture3(dry_env, exe, "--headless", repo)
      assert_equal 75, status.exitstatus, err

      out, err, status = Open3.capture3(env.merge("PATH" => without_podman), RbConfig.ruby, exe, "--events", @events, repo,
                                        stdin_data: "y\n")
      assert_equal 3, status.exitstatus, err
      assert_equal "shotgun: backend podman is not available: podman is not installed\n", err
      refute_match(/\[y\/N\]/, out + err)
      assert_empty out
      assert_no_record(repo)
      exit_event = events.find { |e| e["event"] == "exit" }
      assert_equal "launch_failed", exit_event["reason"]
      assert_equal 3, exit_event["exit_code"]
    end

    # usage errors are found before the engine is asked, so they exit 2 on a
    # host without podman exactly as on one with it (no exit code changes)
    def test_a_host_without_podman_still_exits_2_on_a_usage_error
      cases = {
        "--allow-profiles bogus" => ["--allow-profiles", "bogus", PLAIN],
        "missing repo" => [File.join(@tmp, "does-not-exist")],
        "unknown backend" => ["--backend", "bwrap", PLAIN],
        "backend not allowed" => ["--allow-backends", "bwrap", PLAIN]
      }
      cases.each do |label, args|
        _out, err, status = Open3.capture3(env.merge("PATH" => without_podman), RbConfig.ruby, exe, *args,
                                           stdin_data: "y\n")
        assert_equal 2, status.exitstatus, "#{label}: #{err}"
        refute_match(/is not available/, err, label)
      end
    end

    def test_pi_sandbox_cannot_choose_a_backend
      repo = File.join(@tmp, "repo")
      FileUtils.mkdir_p(repo)
      File.write(File.join(repo, ".pi-sandbox"), %(backend = "podman"\n))
      _out, err, status = Open3.capture3(dry_env, exe, repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/backend/, err)
      assert_match(/unknown/i, err)
    end

    private

    # a PATH with git and sh but no podman
    def without_podman
      bin = File.join(@tmp, "bin")
      FileUtils.mkdir_p(bin)
      %w[git sh].each do |tool|
        path = ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |d| File.join(d, tool) }
                  .find { |f| File.executable?(f) }
        link = File.join(bin, tool)
        File.symlink(path, link) if path && !File.exist?(link)
      end
      bin
    end

    def assert_no_record(repo)
      assert_empty Dir.glob(File.join(Session.dir(repo, home: @home), "*.json")), "no session record"
    end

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
