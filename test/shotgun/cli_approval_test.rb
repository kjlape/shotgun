require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  class CliApprovalTest < Minitest::Test
    # A throwaway $HOME (so the real approval store is untouched) with a repo
    # whose .pi-sandbox pins a profile and whitelists a home path.
    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "repo")
      FileUtils.mkdir_p(File.join(@home, ".bundle"))
      FileUtils.mkdir_p(@repo)
      File.write(File.join(@repo, ".pi-sandbox"), %(profile = "compose"\npaths = ["~/.bundle"]))
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def test_unapproved_request_without_a_tty_refuses_to_launch
      [[@repo], ["run", @repo]].each do |args|
        out, err, status = Open3.capture3(env, exe, *args)
        assert_equal 2, status.exitstatus, args.inspect
        assert_empty out
        assert_match(/^shotgun: .*asks for more than the detected default/, err)
        assert_match(/profile: compose \(pinned; detected: repo\)/, err)
        assert_match(%r{mount read/write: ~/\.bundle}, err)
        assert_match(/^shotgun: not launching/, err)
        refute_match(/would run/, err)
      end
    end

    def test_yolo_launches_without_asking
      [["--yolo", @repo, "echo", "hi"], ["run", "--yolo", @repo, "--", "echo", "hi"]].each do |args|
        out, err, status = Open3.capture3(env, exe, *args)
        assert_equal 0, status.exitstatus, err
        assert_match(/detected profile: compose/, out)
        assert_match(/would run: .* echo hi$/, err)
      end
      refute File.exist?(File.join(@home, ".config", "shotgun", "approvals.json"))
    end

    def test_saved_approval_launches_without_asking
      store = File.join(@home, ".config", "shotgun", "approvals.json")
      FileUtils.mkdir_p(File.dirname(store))
      File.write(store, JSON.generate(@repo => {"profile" => "compose",
                                                "paths" => [["~/.bundle", File.join(@home, ".bundle")]]}))
      _out, err, status = Open3.capture3(env, exe, @repo)
      assert_equal 0, status.exitstatus, err
      # the agent widens its own request: ask again
      File.write(File.join(@repo, ".pi-sandbox"), %(profile = "gui-compose"\npaths = ["~/.bundle"]))
      _out, err, status = Open3.capture3(env, exe, @repo)
      assert_equal 2, status.exitstatus
      assert_match(/not launching/, err)
    end

    def test_detect_needs_no_approval
      out, err, status = Open3.capture3(env, exe, "detect", @repo)
      assert_equal 0, status.exitstatus, err
      assert_equal "compose\n", out
    end

    def test_git_grant_needs_approval_before_launch
      git_init(@repo)
      File.write(File.join(@repo, ".pi-sandbox"), "git = true\n")
      out, err, status = Open3.capture3(env, exe, @repo)
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(%r{^  git: host repo read-only at /host, agent commits in a private clone at /workspace$}, err)
      assert_match(/not approved/, err)
      refute_match(/would run/, err)
      refute File.exist?(File.join(@home, ".config", "shotgun", "sessions")), "no session record before approval"
    end

    def test_git_grant_launches_with_yolo
      git_init(@repo)
      File.write(File.join(@repo, ".pi-sandbox"), "git = true\n")
      out, err, status = Open3.capture3(env, exe, "--yolo", @repo, "echo", "hi")
      assert_equal 0, status.exitstatus, err
      assert_match(/detected profile: repo/, out)
      assert_match(/would run: .* shotgun-setup echo hi$/m, err)
    end

    def test_detect_refuses_git_on_a_compose_repo
      fixture = File.expand_path("../fixtures/override_git_compose", __dir__)
      out, err, status = Open3.capture3(env, exe, "detect", fixture)
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(/git = true needs the repo profile \(resolved: compose\)/, err)
    end

    private

    def git_init(repo)
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", repo, exception: true)
      system(*git, "-C", repo, "commit", "-q", "--allow-empty", "-m", "init", exception: true)
    end

    def env
      {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => @home}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
