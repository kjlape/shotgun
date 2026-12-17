require_relative "../test_helper"
require "open3"
require "fileutils"
require "rbconfig"
require "tmpdir"

module Shotgun
  # `shotgun backends` (D18): each backend, whether it runs on this host with
  # its version, and the guarantees it keeps, in the pitch's format. A fake
  # podman on PATH answers --version; without one, podman is listed as not
  # available and still shows what it keeps.
  class CliBackendsTest < Minitest::Test
    BLOCK = <<~TXT
      podman   available   rootless 6.1
        keeps: repo-only writes, read-only host repo (git mode), secret masking,
               egress allowlist, resource limits, uid remap, image contract,
               nested engine (compose), gui socket, no host env,
               process/network/keyring isolation, signing key delivery
    TXT

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @fake = File.join(@tmp, "fake")
      FileUtils.mkdir_p(@fake)
      bin = File.join(@fake, "podman")
      File.write(bin, <<~'SH')
        #!/bin/sh
        echo "$*" >> "$FAKE_DIR/log"
        [ "$1" = "--version" ] && echo "podman version 6.1.4"
        exit 0
      SH
      File.chmod(0o755, bin)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_lists_podman_with_its_version_and_every_guarantee
      out, err, status = Open3.capture3(env, exe, "backends")
      assert_equal 0, status.exitstatus, err
      assert_equal BLOCK, out
      assert_equal ["--version"], File.readlines(File.join(@fake, "log"), chomp: true),
                   "only podman --version runs (D14)"
    end

    def test_without_podman_it_is_listed_as_not_available_and_still_exits_0
      empty = File.join(@tmp, "empty")
      FileUtils.mkdir_p(empty)
      out, err, status = Open3.capture3(env.merge("PATH" => empty), RbConfig.ruby, exe, "backends")
      assert_equal 0, status.exitstatus, err
      assert_equal BLOCK.sub("available   rootless 6.1", "not available   podman is not installed"), out
    end

    def test_extra_arguments_are_a_usage_error
      out, err, status = Open3.capture3(env, exe, "backends", "extra")
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(/^shotgun: backends takes no arguments$/, err)
      assert_match(/^usage: .*\| shotgun backends$/, err)
    end

    def test_help_lists_the_command
      out, _err, status = Open3.capture3(env, exe, "--help")
      assert_equal 0, status.exitstatus
      assert_includes out, "  backends                  list this host's sandbox backends and the guarantees each keeps\n"
    end

    private

    def env
      {"FAKE_DIR" => @fake, "PATH" => "#{@fake}:#{ENV.fetch("PATH")}"}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
