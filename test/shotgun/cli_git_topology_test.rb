require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  # The host-side git checks through the CLI: a git dir redirect refuses the
  # launch before anything runs, and git metadata a session plants is named
  # once the session ends. Podman is a PATH shim; in "plant" mode it does
  # what an agent could from /workspace, to the repo it was handed.
  class CliGitTopologyTest < Minitest::Test
    SHIM = <<~'SH'
      #!/bin/sh
      [ "$1" = run ] || exit 0
      for arg; do
        case "$arg" in
          *:/workspace:z) repo=${arg%:/workspace:z} ;;
        esac
      done
      if [ "$PLANT" = 1 ]; then
        mkdir -p "$repo/vendor/lib/.git/hooks"
        printf '[core]\n\tfsmonitor = touch /tmp/pwned\n' > "$repo/vendor/lib/.git/config"
        echo "$repo/evil" > "$repo/.git/commondir"
      fi
      exit 0
    SH

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      @bin = File.join(@tmp, "bin")
      FileUtils.mkdir_p([@home, @bin])
      system("git", "init", "-q", "-b", "main", @repo, exception: true)
      File.write(File.join(@bin, "podman"), SHIM)
      File.chmod(0o755, File.join(@bin, "podman"))
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_refuses_to_launch_a_main_checkout_with_a_commondir
      commondir = File.join(@repo, ".git", "commondir")
      File.write(commondir, "#{@repo}/evil\n")
      out, err, status = Open3.capture3(env.merge("SHOTGUN_NO_LAUNCH" => "1"), exe, @repo)
      assert_equal 2, status.exitstatus, out + err
      assert_match(/shotgun: refusing to launch: #{Regexp.escape(commondir)} exists/, err)
      assert_match(/`cat #{Regexp.escape(commondir)}`/, err)
      refute_match(/would run/, err)
    end

    def test_warns_after_a_session_that_planted_git_metadata
      out, err, status = Open3.capture3(env.merge("PLANT" => "1"), exe, @repo)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^shotgun: WARNING: the session changed git metadata/, err)
      assert_match(/^  new: \.git\/commondir$/, err)
      assert_match(/^  new: vendor\/lib\/\.git$/, err)
      assert_match(/^  redirect: #{Regexp.escape(File.join(@repo, ".git", "commondir"))} exists/, err)
      assert_match(/don't run git in or under them/, err)
    end

    def test_quiet_after_a_session_that_left_git_metadata_alone
      out, err, status = Open3.capture3(env, exe, @repo)
      assert_equal 0, status.exitstatus, out + err
      refute_match(/WARNING/, err)
    end

    private

    def env
      {"HOME" => @home, "PATH" => "#{@bin}:#{ENV.fetch("PATH")}"}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
