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

  private

  def exe
    File.expand_path("../../exe/shotgun", __dir__)
  end
end
