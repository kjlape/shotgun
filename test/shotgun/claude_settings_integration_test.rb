require_relative "../integration_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"

# Claude Code's settings files in a real sandbox (bugs/archive/
# claude-settings-env-leaks-host-tokens-into-sandbox.md): neither the repo's
# .claude/settings.local.json nor the host's ~/.claude/settings.json hands
# its env to the sandboxed Claude, and what Claude saves in the former stays
# in the session. Offline: a fake sign-in and a base URL nobody listens on,
# so no model is called.
class Shotgun::ClaudeSettingsIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  LOCAL = JSON.generate("env" => {"LEAK_CANARY" => "host-secret"})
  HOST = JSON.generate("env" => {"HOST_CANARY" => "operator-token", "ANTHROPIC_BASE_URL" => "http://127.0.0.1:9"},
                       "apiKeyHelper" => "echo host-helper")
  # committed settings, so the hook runs whatever the local ones are
  HOOK = JSON.generate("hooks" => {"SessionStart" => [{"hooks" => [
    {"type" => "command", "command" => 'echo "LEAK=$LEAK_CANARY HOST=$HOST_CANARY BASE=$ANTHROPIC_BASE_URL" > /tmp/canary'}
  ]}]})
  # only until its hook has run; it ends with the sandbox
  RUN_CLAUDE = "cd /workspace; claude -p hi >/dev/null 2>&1 & " \
               "i=0; while [ ! -s /tmp/canary ] && [ $i -lt 150 ]; do sleep 0.2; i=$((i+1)); done; cat /tmp/canary; "

  def setup
    super
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    @repo = sandbox_repo(File.join(@tmp, "repo"))
    FileUtils.mkdir_p([File.join(@home, ".claude"), File.join(@repo, ".claude"), File.join(@repo, "mk", ".claude-plugin")])
    File.write(File.join(@home, ".claude", "settings.json"), HOST)
    File.write(File.join(@home, ".claude", ".credentials.json"),
               JSON.generate("claudeAiOauth" => {"accessToken" => "fake", "refreshToken" => "fake", "expiresAt" => 4_102_444_800_000,
                                                 "scopes" => ["user:inference"], "subscriptionType" => "max"}))
    File.write(File.join(@repo, ".claude", "settings.json"), HOOK)
    File.write(File.join(@repo, "mk", ".claude-plugin", "marketplace.json"), %({"name":"mk","owner":{"name":"x"},"plugins":[]}))
    File.write(File.join(@repo, ".gitignore"), ".claude/settings.local.json\n")
    git("init", "-q", "-b", "main")
    git("add", ".")
    git("commit", "-q", "-m", "init")
    File.write(local, LOCAL)
  end

  def teardown
    super
    FileUtils.rm_rf(@tmp) if @tmp
  end

  def test_neither_settings_file_reaches_claudes_environment
    out = launch(RUN_CLAUDE + "cat /workspace/.claude/settings.local.json ~/.claude/settings.json")
    assert_no_canaries(out)
    refute_match(/apiKeyHelper/, after_summary(out))
  end

  # Claude saves by rename, and falls back to writing in place over a mount
  def test_what_claude_saves_in_local_settings_lasts_the_session_and_stays_in_it
    out = launch("cd /workspace && claude plugin marketplace add --scope local ./mk >/dev/null; " \
                 "#{RUN_CLAUDE}cat .claude/settings.local.json; ls -A .claude")
    assert_no_canaries(out)
    assert_includes out, "extraKnownMarketplaces"
    again = launch("cat /workspace/.claude/settings.local.json")
    assert_match(/^\{\}$/, again, "the next session starts over")
  end

  # the other uid maps: the sandbox user still owns the overlay and the copy
  def test_compose_uid_maps_can_use_the_session_files
    File.write(File.join(@repo, "compose.yml"), "services: {}\n")
    out = launch("#{RUN_CLAUDE}echo '{\"a\":1}' > /workspace/.claude/settings.local.json && cat /workspace/.claude/settings.local.json; " \
                 "cat ~/.claude/settings.json; echo x > ~/.claude/settings.json || echo COPY-IS-RO")
    assert_no_canaries(out)
    assert_includes out, %({"a":1})
    assert_includes out, "COPY-IS-RO"
  end

  # git mode: the checkout at /host is covered too
  def test_git_mode_hides_the_hosts_local_settings
    out = launch("#{RUN_CLAUDE}cat /host/.claude/settings.local.json; [ -e /workspace/.claude/settings.local.json ] || echo NOT-CLONED", "--git")
    assert_no_canaries(out)
    assert_match(/^\{\}$/, out)
    assert_includes out, "NOT-CLONED"
  end

  private

  def launch(script, *flags)
    out, status = Open3.capture2e({"HOME" => @home}.merge(podman_engine_env), exe, "--yolo", "--agent", "claude", *flags,
                                  @repo, "--", "sh", "-c", script, stdin_data: "")
    assert status.success?, "#{status}\n#{out}"
    out
  end

  def assert_no_canaries(out)
    assert_match(%r{^LEAK= HOST= BASE=http://127\.0\.0\.1:9$}, out, "Claude's hook ran, with no canary")
    refute_match(/host-secret|operator-token|host-helper/, out)
    assert_equal LOCAL, File.read(local), "the repo's own file is untouched"
    assert_equal HOST, File.read(File.join(@home, ".claude", "settings.json"))
    assert_equal %w[settings.json settings.local.json], Dir.children(File.join(@repo, ".claude")).sort, "no stray files"
    assert_empty Dir.children(File.join(@home, Shotgun::Paths::SESSION_FILES_ROOT)), "the session files are gone"
  end

  def after_summary(out)
    out.split("launching agent…").last
  end

  def local
    File.join(@repo, ".claude", "settings.local.json")
  end

  def git(*args)
    system("git", "-C", @repo, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args, exception: true)
  end
end
