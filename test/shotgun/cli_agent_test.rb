require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  # Choosing the coding agent from the command line: --agent, its summary
  # line, the dry-run argv, and the usage errors.
  class CliAgentTest < Minitest::Test
    def test_dry_run_with_the_flag_runs_that_agent
      with_repo do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, "--headless", "--agent", "claude", repo)
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true), "agent: claude (--agent)"
        assert_match(/ shotgun-agent claude\n\z/, err)
      end
    end

    def test_flag_takes_the_equals_form_any_order_and_run
      with_repo do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, "run", "--agent=codex", "--egress", repo, "--", "codex", "exec", "hi")
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true), "agent: codex (--agent)"
        assert_match(/ shotgun-agent codex exec hi\n\z/, err)
      end
    end

    def test_without_the_flag_pi_launches_as_before
      with_repo do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, repo)
        assert_equal 0, status.exitstatus, err
        refute_match(/^agent: /, out)
        refute_match(/ shotgun-agent /, err)
        assert_match(%r{ localhost/shotgun-agent:latest\n\z}, err)
      end
    end

    def test_unknown_agent_is_a_usage_error
      with_repo do |repo, home|
        _, err, status = Open3.capture3(env(home), exe, "--agent", "aider", repo)
        assert_equal 2, status.exitstatus
        assert_match(/unknown agent "aider" \(expected one of: pi, claude, codex\)/, err)
      end
    end

    def test_help_mentions_the_flag
      out, _, status = Open3.capture3(exe, "--help")
      assert_equal 0, status.exitstatus
      assert_match(/\[--agent <name>\]/, out)
      assert_match(/--agent <name> +run pi, claude, codex/, out)
    end

    private

    def with_repo(pi_sandbox = nil)
      Dir.mktmpdir do |tmp|
        tmp = File.realpath(tmp)
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(repo)
        File.write(File.join(repo, ".pi-sandbox"), pi_sandbox) if pi_sandbox
        yield repo, File.join(tmp, "home")
      end
    end

    def env(home)
      {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => home}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
