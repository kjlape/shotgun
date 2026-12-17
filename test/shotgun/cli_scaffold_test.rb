require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  # `shotgun scaffold` through the CLI: it must create the Containerfile and
  # set the config key, and do nothing else — no podman call, no approval
  # record, no session store — because the next real launch is where the
  # prompt and build happen (slice 03's gate, unchanged). Podman is replaced
  # by a PATH shim that logs every invocation, and HOME points at a tmpdir so
  # the test can prove the approval/session stores were never touched.
  class CliScaffoldTest < Minitest::Test
    SHIM = <<~'SH'
      #!/bin/sh
      echo "$*" >> "$PODMAN_LOG"
      exit 0
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @shim = File.join(@tmp, "bin")
      @log = File.join(@tmp, "podman.log")
      FileUtils.mkdir_p([@home, @repo, @shim])
      File.write(File.join(@shim, "podman"), SHIM)
      File.chmod(0o755, File.join(@shim, "podman"))
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_scaffold_creates_the_file_and_config_line_and_nothing_else
      out, err, status = Open3.capture3(cli_env, exe, "scaffold", chdir: @repo)

      assert_equal 0, status.exitstatus, err
      assert_match(%r{created sandbox/Containerfile}, out)
      assert_match(/set containerfile = "sandbox\/Containerfile" in \.pi-sandbox/, out)
      assert_empty podman_calls, "scaffold never runs podman"
      refute File.exist?(File.join(@home, ".config", "shotgun")),
             "no approval record and no session store is written"
      assert File.file?(File.join(@repo, "sandbox", "Containerfile"))
      config = File.read(File.join(@repo, ".pi-sandbox"))
      assert_includes config, "containerfile = \"sandbox/Containerfile\""
    end

    # The dry run keeps slice 03's approval checks even with --yolo, so the
    # scaffolded file flows straight into the existing prompt/build wiring.
    def test_the_following_dry_run_shows_the_built_from_line_without_podman
      _out, err, status = Open3.capture3(cli_env, exe, "scaffold", chdir: @repo)
      assert_equal 0, status, err

      out, err, status = Open3.capture3(dry_env, exe, "--yolo", "run", @repo)

      assert_equal 0, status.exitstatus, err
      assert_match(/detected profile: repo\nbackend: podman \(rootless\)\nimage: localhost\/shotgun-.+:repo \(built from sandbox\/Containerfile\)/, out)
      assert_match(/would run: .*localhost\/shotgun-.+:repo$/, err)
      assert_empty podman_calls, "the dry run builds nothing"
    end

    def test_a_second_scaffold_refuses_rather_than_clobbering
      _out, err, status = Open3.capture3(cli_env, exe, "scaffold", chdir: @repo)
      assert_equal 0, status, err
      recipe = File.read(File.join(@repo, "sandbox", "Containerfile"))
      config = File.read(File.join(@repo, ".pi-sandbox"))

      out, err, status = Open3.capture3(cli_env, exe, "scaffold", chdir: @repo)

      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(/already exists/, err)
      assert_match(/usage:/, err)
      assert_equal recipe, File.read(File.join(@repo, "sandbox", "Containerfile"))
      assert_equal config, File.read(File.join(@repo, ".pi-sandbox"))
      assert_equal 1, config.lines.count { |line| line =~ /\Acontainerfile\s*=/ }
    end

    def test_file_flag_writes_where_told_and_the_config_stays_parseable
      out, err, status = Open3.capture3(cli_env, exe, "scaffold", "--file", "images/dev.Containerfile", chdir: @repo)

      assert_equal 0, status.exitstatus, err
      assert_match(%r{created images/dev\.Containerfile}, out)
      assert File.file?(File.join(@repo, "images", "dev.Containerfile"))
      assert_includes File.read(File.join(@repo, ".pi-sandbox")),
                      "containerfile = \"images/dev.Containerfile\""

      _out, err, status = Open3.capture3(dry_env, exe, "--yolo", "run", @repo)
      assert_equal 0, status.exitstatus, err
      assert_match(/built from images\/dev\.Containerfile/, _out)
    end

    def test_scaffold_rejects_unknown_arguments
      out, err, status = Open3.capture3(cli_env, exe, "scaffold", "--explode", chdir: @repo)

      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(/scaffold takes only \[--file <path>\]/, err)
      refute File.exist?(File.join(@repo, "sandbox"))
    end

    def test_file_flag_naming_the_config_is_refused_and_creates_nothing
      out, err, status = Open3.capture3(cli_env, exe, "scaffold", "--file", ".pi-sandbox", chdir: @repo)

      refute_equal 0, status.exitstatus
      assert_empty out
      assert_match(/\.pi-sandbox.*config/, err)
      assert_empty Dir.children(@repo), "nothing is created"
      assert_empty podman_calls
    end

    private

    def cli_env
      {"HOME" => @home, "PATH" => "#{@shim}:#{ENV.fetch('PATH')}", "PODMAN_LOG" => @log}
    end

    def dry_env
      cli_env.merge("SHOTGUN_NO_LAUNCH" => "1")
    end

    # @return [Array<String>] one entry per podman invocation, args joined
    def podman_calls
      File.exist?(@log) ? File.readlines(@log).map(&:chomp) : []
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
