require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"

# A supervisor's per-run linked worktree, never approved, whose .pi-sandbox
# asks for git mode and a narrowing profile pin: a real headless launch with
# --git --profile repo runs on the repo profile (no nested engine), with the
# checkout read-only at /host and the agent committing in its private clone,
# and deliver lands the commit.
class Shotgun::NarrowingFlagsIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"].freeze

  def test_headless_flags_launch_git_mode_on_the_repo_profile_in_a_fresh_worktree
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      main = File.join(tmp, "app")
      events = File.join(tmp, "events.jsonl")
      FileUtils.mkdir_p(home)
      system(*GIT, "init", "-q", "-b", "main", main, exception: true)
      File.write(File.join(main, "docker-compose.yml"), "services: {}\n")
      File.write(File.join(main, ".pi-sandbox"), %(git = true\nprofile = "repo"\n))
      system(*GIT, "-C", main, "add", ".", exception: true)
      system(*GIT, "-C", main, "commit", "-q", "-m", "init", exception: true)
      wt = sandbox_repo(File.join(tmp, "runs", "run-1"))
      system(*GIT, "-C", main, "worktree", "add", "-q", "-b", "run-1", wt, exception: true)
      env = {"HOME" => home, **podman_engine_env}

      _out, err, status = Open3.capture3(env, exe, "--headless", wt, "true")
      assert_equal 75, status.exitstatus, err

      script = <<~SH
        set -e
        test -z "$DOCKER_HOST"
        test ! -e /dev/fuse
        test -d .git
        if touch /host/planted 2>/dev/null; then exit 20; fi
        echo agent > work.txt
        git add work.txt
        git commit -q -m 'agent work'
      SH
      out, err, status = Open3.capture3(env, exe, "--headless", "--git", "--profile", "repo", "--allow-profiles", "repo",
                                        "--events", events, wt, "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^profile: repo \(--profile; detected: compose\)$/, out)
      refute File.exist?(File.join(wt, "planted")), "the checkout is read-only"
      lines = File.readlines(events).map { |l| JSON.parse(l) }
      launch = lines.find { |e| e["event"] == "launch" }
      assert_equal ["repo", "--profile", "--git"], launch.values_at("profile", "profile_source", "git_source")
      assert_equal ["agent_exited", 0], lines.last.values_at("reason", "exit_code")

      out, err, status = Open3.capture3(env, exe, "deliver", wt)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/#{Regexp.escape(launch["branch"])}  1 commit  "agent work"/, out)
    end
  end
end
