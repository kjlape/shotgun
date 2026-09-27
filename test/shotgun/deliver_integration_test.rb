require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"

# A real git-mode session commits in its volume; `shotgun deliver` then lands
# the commit on the host through podman unshare, from a volume the host user
# can't read directly.
class Shotgun::DeliverIntegrationTest < Minitest::Test
  def setup
    skip "set SHOTGUN_INTEGRATION=1 to run integration tests" unless ENV["SHOTGUN_INTEGRATION"]
    skip "podman not installed" unless system("podman", "--version", out: File::NULL, err: File::NULL)
  end

  def test_deliver_lands_a_sandbox_commit_as_a_host_branch
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      repo = File.join(tmp, "client")
      canary = File.join(tmp, "canary")
      FileUtils.mkdir_p(home)
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", repo, exception: true)
      File.write(File.join(repo, ".pi-sandbox"), "git = true\n")
      system(*git, "-C", repo, "add", ".pi-sandbox", exception: true)
      system(*git, "-C", repo, "commit", "-q", "-m", "init", exception: true)
      # the user's init template may pick the branch name; compare, don't assume
      head = File.read(File.join(repo, ".git", "HEAD"))
      tip = IO.popen(["git", "-C", repo, "rev-parse", "HEAD"], &:read).strip

      # the agent also poisons its clone: none of this may run on the host
      script = <<~SH
        git commit -q --allow-empty -m 'agent work' || exit 10
        git config core.fsmonitor 'touch #{canary}'
        git config uploadpack.packObjectsHook 'touch #{canary}'
        printf '#!/bin/sh\\ntouch #{canary}\\n' > .git/hooks/reference-transaction
        chmod +x .git/hooks/reference-transaction
      SH
      out, err, status = Open3.capture3({"HOME" => home}, exe, "--yolo", repo, "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      record = JSON.parse(File.read(Dir.glob(File.join(Shotgun::Session.dir(repo, home: home), "*.json")).first))
      branch = "shotgun/#{record["id"]}"

      begin
        out, err, status = Open3.capture3({"HOME" => home}, exe, "deliver", repo)
        assert_equal 0, status.exitstatus, out + err
        assert_equal <<~OUT, out
          → delivering agent work from 1 completed session:
              #{branch}  1 commit  "agent work"
            delivered 1 branch to #{repo}
        OUT
        log, = Open3.capture2("git", "-C", repo, "log", "-1", "--format=%s", branch)
        assert_equal "agent work", log.strip
        assert_equal head, File.read(File.join(repo, ".git", "HEAD")), "nothing is checked out"
        assert_equal tip, IO.popen(["git", "-C", repo, "rev-parse", "HEAD"], &:read).strip, "the user's branch is unmoved"
        refute File.exist?(canary), "deliver ran the clone's config or hooks"
        foreign = Dir.glob(File.join(repo, ".git", "**", "*"), File::FNM_DOTMATCH)
                     .reject { |p| File.lstat(p).uid == Process.uid }
        assert_empty foreign, "everything deliver wrote in the host repo belongs to the user"

        out, err, status = Open3.capture3({"HOME" => home}, exe, "deliver", repo)
        assert_equal 0, status.exitstatus, err
        assert_equal "nothing to deliver\n", out
      ensure
        system("podman", "volume", "rm", "-f", record["volume"], Shotgun::Slug.state_volume(repo),
               out: File::NULL, err: File::NULL)
      end
    end
  end

  # podman ps only renders its --format template per row, so a template podman
  # can't execute fails only while a session container is actually up
  def test_deliver_waits_for_a_running_session_to_end
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      repo = File.join(tmp, "client")
      FileUtils.mkdir_p(home)
      git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", repo, exception: true)
      File.write(File.join(repo, ".pi-sandbox"), "git = true\n")
      system(*git, "-C", repo, "add", ".pi-sandbox", exception: true)
      system(*git, "-C", repo, "commit", "-q", "-m", "init", exception: true)
      sessions = Shotgun::Session.dir(repo, home: home)
      log = File.join(tmp, "launch.log")

      pid = Process.spawn({"HOME" => home}, exe, "--yolo", repo, "sh", "-c",
                          "git commit -q --allow-empty -m 'agent work' && touch .committed && exec sleep 300",
                          in: File::NULL, out: log, err: log)
      record = nil
      begin
        # the record is written before the container starts
        wait_for("session record") { record = Dir.glob(File.join(sessions, "*.json")).first }
        record = JSON.parse(File.read(record))
        wait_for("session container") { Shotgun::Session.running_ids.include?(record["id"]) }
        wait_for("agent commit") do
          system("podman", "exec", running_container(record["id"]), "test", "-f", "/workspace/.committed",
                 out: File::NULL, err: File::NULL)
        end

        out, err, status = Open3.capture3({"HOME" => home}, exe, "deliver", repo)
        assert_equal 0, status.exitstatus, out + err
        assert_equal "nothing to deliver\n", out, "a running session is not delivered"
        refute system("git", "-C", repo, "rev-parse", "--verify", "-q", record["branch"], out: File::NULL)

        stop_session(record["id"])
        Process.wait(pid)
        pid = nil
        out, err, status = Open3.capture3({"HOME" => home}, exe, "deliver", repo)
        assert_equal 0, status.exitstatus, out + err
        assert_match(/#{Regexp.escape(record["branch"])}  1 commit  "agent work"/, out)
      ensure
        stop_session(record["id"]) if record
        if pid
          Process.kill("TERM", pid) rescue Errno::ESRCH
          Process.wait(pid)
        end
        system("podman", "volume", "rm", "-f", *(record && record["volume"]), Shotgun::Slug.state_volume(repo),
               out: File::NULL, err: File::NULL)
      end
    end
  end

  private

  def wait_for(what, timeout: 60)
    deadline = Time.now + timeout
    until (result = yield)
      flunk "timed out waiting for #{what}" if Time.now > deadline
      sleep 0.2
    end
    result
  end

  def running_container(id)
    IO.popen(["podman", "ps", "-q", "--filter", "label=#{Shotgun::Session::LABEL}=#{id}"], &:read).split.first
  end

  # removes the session's container whatever state the test left it in
  def stop_session(id)
    ids = IO.popen(["podman", "ps", "-aq", "--filter", "label=#{Shotgun::Session::LABEL}=#{id}"], &:read).split
    system("podman", "rm", "-f", "-t", "0", *ids, out: File::NULL, err: File::NULL) unless ids.empty?
  end

  def exe
    File.expand_path("../../exe/shotgun", __dir__)
  end
end
