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

    def test_claude_forwards_its_files_read_only_into_a_session_only_home
      with_repo do |repo, home|
        dir = File.join(home, ".claude")
        FileUtils.mkdir_p(File.join(dir, "projects"))
        File.write(File.join(dir, ".credentials.json"), "{}")
        File.write(File.join(dir, "settings.json"), "{}")
        out, err, status = Open3.capture3(env(home), exe, "--headless", "--agent", "claude", repo)
        assert_equal 0, status.exitstatus, err
        lines = out.lines(chomp: true)
        assert_includes lines, "forwarding (read-only): ~/.claude/.credentials.json, ~/.claude/settings.json"
        assert_includes lines, "agent home: /home/dev/.claude (writable, this session only)"
        assert_includes err, " -v #{dir}/.credentials.json:/home/dev/.claude/.credentials.json:ro "
        assert_includes err, " --tmpfs /home/dev/.claude:rw,exec,nosuid,nodev,mode\\=0700,U "
        refute_includes err, "#{dir}/projects"
      end
    end

    def test_a_pi_sandbox_path_cannot_reach_claudes_state
      with_repo(%(paths = ["~/.claude"]\n)) do |repo, home|
        _, err, status = Open3.capture3(env(home), exe, "--agent", "claude", repo)
        assert_equal 2, status.exitstatus
        assert_match(%r{reaches ~/.claude\)}, err)
      end
    end

    def test_codex_forwards_its_credentials_read_only_and_its_config_to_the_side_path
      with_repo do |repo, home|
        dir = File.join(home, ".codex")
        FileUtils.mkdir_p(File.join(dir, "sessions"))
        File.write(File.join(dir, "auth.json"), "{}")
        File.write(File.join(dir, "config.toml"), "")
        out, err, status = Open3.capture3(env(home), exe, "--headless", "--agent", "codex", repo)
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true), "forwarding (read-only): ~/.codex/auth.json, ~/.codex/config.toml"
        assert_includes out.lines(chomp: true), "agent home: /home/dev/.codex (writable, this session only)"
        assert_includes err, " -v #{dir}/auth.json:/home/dev/.codex/auth.json:ro "
        assert_includes err, " -v #{dir}/config.toml:#{Agent::CODEX_FORWARDED_CONFIG}:ro "
        assert_includes err, " -e CODEX_HOME\\=/home/dev/.codex "
        refute_includes err, "#{dir}/sessions"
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
