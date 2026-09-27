require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "shellwords"
require "tmpdir"

module Shotgun
  # git = true through the CLI launch path: the session record lands on the
  # host before podman would start, and the argv clones into a session volume.
  class CliSessionTest < Minitest::Test
    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      FileUtils.mkdir_p(@home)
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", @repo, exception: true)
      system(*git, "-C", @repo, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
      File.write(File.join(@repo, ".pi-sandbox"), "git = true\n")
      @head = IO.popen(["git", "-C", @repo, "rev-parse", "HEAD"], &:read).strip
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_git_launch_writes_the_session_record_and_runs_in_the_clone
      out, err, status = Open3.capture3(env, exe, "--yolo", @repo, "echo", "hi")
      assert_equal 0, status.exitstatus, err

      dir = File.join(@home, ".config", "shotgun", "sessions", Shotgun::Slug.state_volume(@repo))
      files = Dir.glob(File.join(dir, "*.json"))
      assert_equal 1, files.size
      record = JSON.parse(File.read(files.first))
      id = record["id"]
      assert_equal File.join(dir, "#{id}.json"), files.first
      assert_equal false, record["delivered"]
      assert_equal @head, record["base"]
      assert_equal @repo, record["repo"]
      assert_equal "shotgun/#{id}", record["branch"]

      assert_match(/^read-only: #{Regexp.escape(@repo)} → \/host$/, out)
      assert_match(%r{^private clone: session #{id} → /workspace \(branch shotgun/#{id}\)$}, out)
      refute_match(/mounting: #{Regexp.escape(@repo)} → \/workspace/, out)

      argv = would_run(err)
      assert_includes argv, "#{@repo}:/host:ro,z"
      assert_includes argv, "#{record["volume"]}:/workspace"
      assert_includes argv, "shotgun.session=#{id}"
      assert_equal ["shotgun-setup", "echo", "hi"], argv.last(3)
      assert_includes setup_script(argv), "git switch --quiet -c shotgun/#{id} #{@head}"
    end

    def test_repo_local_identity_reaches_the_clone
      system("git", "-C", @repo, "config", "user.email", "local@example.com", exception: true)
      _out, err, status = Open3.capture3(env, exe, "--yolo", @repo)
      assert_equal 0, status.exitstatus, err
      script = setup_script(would_run(err))
      assert_includes script, "git config user.email local@example.com"
      assert_includes script, "git config user.name #{Shotgun::Session::FALLBACK_NAME}"
    end

    def test_no_identity_falls_back
      _out, err, status = Open3.capture3(env, exe, "--yolo", @repo)
      assert_equal 0, status.exitstatus, err
      script = setup_script(would_run(err))
      assert_includes script, "git config user.name #{Shotgun::Session::FALLBACK_NAME}"
      assert_includes script, "git config user.email #{Shotgun::Session::FALLBACK_EMAIL}"
    end

    def test_launch_notices_ended_undelivered_sessions
      bin = File.join(@tmp, "bin")
      FileUtils.mkdir_p(bin)
      running = File.join(@tmp, "running")
      File.write(running, "")
      File.write(File.join(bin, "podman"), "#!/bin/sh\ncat #{Shellwords.escape(running)}\n")
      File.chmod(0o755, File.join(bin, "podman"))
      shim = env.merge("PATH" => "#{bin}:#{ENV["PATH"]}")
      dir = Shotgun::Session.dir(@repo, home: @home)

      # the session this launch starts is written after the summary: not counted
      out, err, status = Open3.capture3(shim, exe, "--yolo", @repo)
      assert_equal 0, status.exitstatus, err
      refute_match(/awaiting delivery/, out)
      first = Shotgun::Session.all(dir).first["id"]

      %w[20260101-000000-aaaa 20260101-000000-bbbb].each do |id|
        Shotgun::Session.write(dir, Shotgun::Session.new_record(@repo, id: id, base: @head))
      end
      File.write(running, "#{first}\n") # still running → not awaiting delivery
      out, err, status = Open3.capture3(shim, exe, "--yolo", @repo)
      assert_equal 0, status.exitstatus, err
      lines = out.lines.map(&:chomp)
      assert_equal "detected profile: repo", lines[0]
      assert_equal "2 completed sessions awaiting delivery — run `shotgun deliver`", lines[1]

      Shotgun::Session.all(dir).each { |r| Shotgun::Session.write(dir, r.merge("delivered" => true)) }
      out, err, status = Open3.capture3(shim, exe, "--yolo", @repo)
      assert_equal 0, status.exitstatus, err
      refute_match(/awaiting delivery/, out)
    end

    def test_launch_goes_ahead_when_podman_cannot_be_asked
      dir = Shotgun::Session.dir(@repo, home: @home)
      Shotgun::Session.write(dir, Shotgun::Session.new_record(@repo, id: "20260101-000000-aaaa", base: @head))
      bin = File.join(@tmp, "bin")
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "podman"), "#!/bin/sh\nexit 125\n")
      File.chmod(0o755, File.join(bin, "podman"))
      out, err, status = Open3.capture3(env.merge("PATH" => "#{bin}:#{ENV["PATH"]}"), exe, "--yolo", @repo)
      assert_equal 0, status.exitstatus, err
      refute_match(/awaiting delivery/, out)
      assert_match(/would run: /, err)
    end

    private

    # the host's own git config must not leak into the fixture's identity
    def env
      {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => @home, "GIT_CONFIG_GLOBAL" => "/dev/null",
       "GIT_CONFIG_SYSTEM" => "/dev/null", "GIT_CONFIG_NOSYSTEM" => "1"}
    end

    def would_run(err)
      Shellwords.split(err[/would run: (.*)\z/m, 1])
    end

    def setup_script(argv)
      argv[argv.index("shotgun-setup") - 1]
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
