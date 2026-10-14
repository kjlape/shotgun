require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"

# The bugs' repros, run in a real sandbox: what the agent plants from
# /workspace is named on the host when the session ends, and a planted
# commondir refuses the next launch.
class Shotgun::GitTopologyIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def test_planted_nested_repo_and_commondir_are_reported_and_refuse_the_next_launch
    Dir.mktmpdir do |dir|
      repo = sandbox_repo(File.join(dir, "repo"))
      system("git", "init", "-q", "-b", "main", repo, exception: true)
      script = "git init -q vendor/lib && git config -f vendor/lib/.git/config core.fsmonitor 'touch /tmp/x' " \
               "&& git init -q --bare evil && echo #{repo}/evil > .git/commondir"
      out, err, status = Open3.capture3(exe, "run", repo, "--", "sh", "-c", script)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^shotgun: WARNING: the session changed git metadata/, err)
      assert_match(/^  new: \.git\/commondir$/, err)
      assert_match(/^  new: evil \(bare git dir\)$/, err)
      assert_match(/^  new: vendor\/lib\/\.git$/, err)

      out, err, status = Open3.capture3(exe, "run", repo, "--", "true")
      assert_equal 2, status.exitstatus, out + err
      assert_match(/refusing to launch: #{Regexp.escape(File.join(repo, ".git", "commondir"))} exists/, err)
    end
  end

  def test_git_init_in_a_plain_dir_is_reported
    Dir.mktmpdir do |dir|
      repo = sandbox_repo(dir)
      out, err, status = Open3.capture3(exe, "run", repo, "--", "git", "init", "-q")
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^  new: \.git$/, err)
    end
  end

  def test_a_session_that_only_commits_is_quiet
    Dir.mktmpdir do |dir|
      repo = sandbox_repo(dir)
      system("git", "init", "-q", "-b", "main", repo, exception: true)
      out, err, status = Open3.capture3(exe, "run", repo, "--", "sh", "-c",
                                        "echo hi > f && git add f && git -c user.name=t -c user.email=t@t commit -qm f")
      assert_equal 0, status.exitstatus, out + err
      refute_match(/WARNING/, err)
    end
  end
end
