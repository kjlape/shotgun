require_relative "../test_helper"
require "open3"
require "fileutils"
require "json"
require "tmpdir"

module Shotgun
  # A supervisor's narrowing flags: --git (git mode from the host) and
  # --profile (a profile no wider than the detected one). Neither needs an
  # approval, so a headless launch on a fresh worktree, whose realpath no
  # approval names, goes ahead when the flags cover what .pi-sandbox asks.
  class CliNarrowingFlagsTest < Minitest::Test
    GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"].freeze

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      @repo = File.join(@tmp, "app")
      @events = File.join(@tmp, "events.jsonl")
      FileUtils.mkdir_p(File.join(@home, ".bundle"))
      FileUtils.mkdir_p(@repo)
      system(*GIT, "init", "-q", "-b", "main", @repo, exception: true)
      File.write(File.join(@repo, "docker-compose.yml"), "services: {}\n")
      system(*GIT, "-C", @repo, "add", ".", exception: true)
      system(*GIT, "-C", @repo, "commit", "-q", "-m", "init", exception: true)
    end

    def teardown
      FileUtils.rm_rf(@tmp)
    end

    def pi_sandbox(text, repo: @repo)
      File.write(File.join(repo, ".pi-sandbox"), text)
    end

    def events
      File.readlines(@events).map { |line| JSON.parse(line) }
    end

    def store
      File.join(@home, ".config", "shotgun", "approvals.json")
    end

    def test_flags_covering_git_and_a_pin_launch_an_unapproved_repo_headless
      pi_sandbox(%(git = true\nprofile = "repo"\n))
      _out, err, status = Open3.capture3(env, exe, "--headless", @repo, "true")
      assert_equal 75, status.exitstatus, err
      assert_match(/profile: repo \(pinned; detected: compose\)/, err)

      out, err, status = Open3.capture3(env, exe, "--headless", "--git", "--profile", "repo", "--session-id", "run-1",
                                        "--events", @events, @repo, "true")
      assert_equal 0, status.exitstatus, err
      assert_match(/^profile: repo \(--profile; detected: compose\)$/, out)
      assert_match(/^git mode: on \(--git\)$/, out)
      assert_match(%r{^read-only: #{Regexp.escape(@repo)} → /host$}, out)
      assert_match(%r{would run: .*#{Regexp.escape(@repo)}:/host:ro,z}, err)
      refute_match(%r{/dev/fuse}, err, "the narrowed profile has no nested engine")

      launch = events.find { |e| e["event"] == "launch" }
      assert_equal "repo", launch["profile"]
      assert_equal "compose", launch["detected_profile"]
      assert_equal "--profile", launch["profile_source"]
      assert_equal "--git", launch["git_source"]
      assert_equal true, launch["git"]
      record = JSON.parse(File.read(File.join(Session.dir(@repo, home: @home), "run-1.json")))
      assert_equal "--git", record["git_source"]
      assert_equal "--profile", record["profile_source"]
      stored = File.exist?(store) ? JSON.parse(File.read(store)) : {}
      refute stored.dig(@repo, "profile"), "nothing was approved, so nothing is saved"
    end

    def test_a_fresh_linked_worktree_launches_headless_with_the_flags
      pi_sandbox(%(git = true\nprofile = "repo"\n))
      system(*GIT, "-C", @repo, "add", ".", exception: true)
      system(*GIT, "-C", @repo, "commit", "-q", "-m", "sandbox config", exception: true)
      wt = File.join(@tmp, "runs", "run-7")
      system(*GIT, "-C", @repo, "worktree", "add", "-q", "-b", "run-7", wt, exception: true)

      _out, err, status = Open3.capture3(env, exe, "--headless", wt, "true")
      assert_equal 75, status.exitstatus, err
      out, err, status = Open3.capture3(env, exe, "--headless", "--git", "--profile=repo", "--allow-profiles", "repo",
                                        "--events", @events, wt, "true")
      assert_equal 0, status.exitstatus, err
      assert_match(%r{^read-only: #{Regexp.escape(File.join(@repo, ".git"))} → .* \(git worktree\)$}, out)
      assert_equal "dry_run", events.last["reason"]
    end

    def test_anything_else_pi_sandbox_asks_still_needs_approval
      pi_sandbox(%(git = true\nprofile = "repo"\npaths = ["~/.bundle"]\n))
      _out, err, status = Open3.capture3(env, exe, "--headless", "--git", "--profile", "repo", @repo, "true")
      assert_equal 75, status.exitstatus, err
      assert_match(%r{mount read/write: ~/\.bundle}, err)
      refute_match(/git: host repo read-only/, err, "--git already decided git mode")
    end

    def test_profile_flag_never_widens
      _out, err, status = Open3.capture3(env, exe, "--headless", "--profile", "gui", "--events", @events, @repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/--profile gui is wider than the detected profile compose/, err)
      ended = events.last
      assert_equal %w[exit], events.map { |e| e["event"] }
      assert_equal "refused", ended["reason"]
      assert_equal "profile_widening", ended["refusal"]
      assert_equal "gui", ended["profile"]
      assert_equal "compose", ended["detected_profile"]
      assert_empty Session.records(Session.dir(@repo, home: @home)), "no session record"

      # a wider .pi-sandbox pin is out of the flag's reach, approved or not
      plain = File.join(@tmp, "plain")
      FileUtils.mkdir_p(plain)
      pi_sandbox(%(profile = "compose"\n), repo: plain)
      _out, err, status = Open3.capture3(env, exe, "--yolo", "--profile", "compose", plain)
      assert_equal 2, status.exitstatus, err
      assert_match(/wider than the detected profile repo/, err)
    end

    def test_git_flag_is_refused_off_the_repo_profile
      _out, err, status = Open3.capture3(env, exe, "--headless", "--git", "--events", @events, @repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/shotgun: --git needs the repo profile \(resolved: compose\)/, err)
      assert_equal "git_needs_repo_profile", events.last["refusal"]
      assert_equal "compose", events.last["profile"]
    end

    def test_a_pi_sandbox_git_grant_off_the_repo_profile_names_the_refusal_too
      pi_sandbox("git = true\n")
      _out, err, status = Open3.capture3(env, exe, "--headless", "--events", @events, @repo)
      assert_equal 2, status.exitstatus, err
      assert_match(/\.pi-sandbox: git = true needs the repo profile \(resolved: compose\)/, err)
      assert_equal "git_needs_repo_profile", events.last["refusal"]
    end

    def test_unknown_profile_is_a_plain_refusal
      _out, err, status = Open3.capture3(env, exe, "--profile", "docker", "--events", @events, @repo)
      assert_equal 2, status.exitstatus
      assert_match(/--profile: unknown profile "docker"/, err)
      assert_nil events.last["refusal"]
    end

    def test_flags_are_in_the_usage
      out, = Open3.capture3(env, exe, "--help")
      assert_match(/\[--git\] \[--profile <name>\]/, out)
      assert_match(/^  --git /, out)
      assert_match(/^  --profile <name> .*only narrows/, out)
    end

    private

    def env
      {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => @home,
       "WAYLAND_DISPLAY" => "wayland-0", "XDG_RUNTIME_DIR" => "/run/user/1000"}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
