require_relative "../test_helper"
require "fileutils"
require "tmpdir"
require "json"

class Shotgun::HarnessTest < Minitest::Test
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, "home")
    # an "outside home" root, e.g. /usr/share or a dotfiles checkout
    @outside = File.join(@tmp, "outside")
    FileUtils.mkdir_p(@home)
    @old_home = ENV["HOME"]
    ENV["HOME"] = @home
  end

  def teardown
    ENV["HOME"] = @old_home
    FileUtils.rm_rf(@tmp)
  end

  def pi_agent
    dir = File.join(@home, ".pi", "agent")
    FileUtils.mkdir_p(dir)
    dir
  end

  def skill(dir, name)
    sdir = File.join(dir, name)
    FileUtils.mkdir_p(sdir)
    File.write(File.join(sdir, "SKILL.md"), "# #{name}\n")
    sdir
  end

  def forwarding
    Shotgun::Harness.forwarding("pi", home: @home)
  end

  def test_forwards_vetted_files_read_only
    agent = pi_agent
    %w[models.json auth.json settings.json].each { |f| File.write(File.join(agent, f), "{}") }
    result = forwarding
    assert result.any?
    assert_equal [
      [File.join(agent, "models.json"), "/home/dev/.pi/agent/models.json", "ro"],
      [File.join(agent, "auth.json"), "/home/dev/.pi/agent/auth.json", "ro"],
      [File.join(agent, "settings.json"), "/home/dev/.pi/agent/settings.json", "ro"]
    ], result.mounts
    assert_equal ["~/.pi/agent/models.json", "~/.pi/agent/auth.json", "~/.pi/agent/settings.json"], result.forwarded
    assert_equal 5, result.missing.size
    assert result.summary_lines.first.start_with?("forwarding (read-only): ~/.pi/agent/models.json")
    assert_includes result.summary_lines, "skipping ~/.agents/skills: does not exist on the host"
  end

  def test_resolves_stow_symlinked_skill_entries
    agent = pi_agent
    FileUtils.mkdir_p(File.join(@home, ".agents", "skills"))
    # real skills living elsewhere; symlinked in, stow-style
    omarchy = skill(File.join(@outside, "agents/skills"), "omarchy")
    pitch = skill(File.join(@home, "dev/dotfiles/skills"), "draft-pitch")
    File.symlink(omarchy, File.join(@home, ".agents/skills/omarchy"))
    File.symlink(pitch, File.join(@home, ".agents/skills/draft-pitch"))
    # a real directory entry alongside
    crash = skill(File.join(agent, "skills"), "diagnose-crash")

    result = forwarding
    assert_equal [
      [pitch, "/home/dev/.agents/skills/draft-pitch", "ro"],
      [omarchy, "/home/dev/.agents/skills/omarchy", "ro"],
      [crash, "/home/dev/.pi/agent/skills/diagnose-crash", "ro"]
    ], result.mounts
    assert_includes result.forwarded, "~/.agents/skills (2)"
    assert_includes result.forwarded, "~/.pi/agent/skills (1)"
  end

  def test_allows_targets_outside_home
    pi_agent
    FileUtils.mkdir_p(File.join(@home, ".agents", "skills"))
    omarchy = skill(File.join(@outside, "skills"), "omarchy")
    File.symlink(omarchy, File.join(@home, ".agents/skills/omarchy"))
    result = forwarding
    assert_includes result.mounts, [omarchy, "/home/dev/.agents/skills/omarchy", "ro"]
  end

  def test_refuses_symlink_reaching_a_protected_path
    agent = pi_agent
    FileUtils.mkdir_p(File.join(@home, ".ssh"))
    File.symlink(File.join(@home, ".ssh"), File.join(agent, "skills"))
    error = assert_raises(Shotgun::Error) { forwarding }
    assert_match(/protected path/, error.message)
  end

  def test_refuses_symlink_reaching_home
    FileUtils.mkdir_p(File.join(@home, ".agents"))
    File.symlink(@home, File.join(@home, ".agents/skills"))
    error = assert_raises(Shotgun::Error) { forwarding }
    assert_match(/home directory/, error.message)
  end

  def test_skips_dangling_entries
    pi_agent
    FileUtils.mkdir_p(File.join(@home, ".agents", "skills"))
    live = skill(File.join(@outside, "skills"), "live")
    File.symlink(live, File.join(@home, ".agents/skills/live"))
    File.symlink(File.join(@outside, "gone"), File.join(@home, ".agents/skills/gone"))
    result = forwarding
    assert_equal [[live, "/home/dev/.agents/skills/live", "ro"]], result.mounts
    assert_includes result.forwarded, "~/.agents/skills (1)"
  end

  def test_empty_directory_mounts_whole
    FileUtils.mkdir_p(File.join(@home, ".pi", "agent", "prompts"))
    result = forwarding
    assert_includes result.mounts,
      [File.join(@home, ".pi", "agent", "prompts"), "/home/dev/.pi/agent/prompts", "ro"]
  end

  def test_missing_setup_is_silent
    result = forwarding
    refute result.any?
    assert_empty result.mounts
    assert_empty result.summary_lines
    assert_equal 8, result.missing.size
  end

  def test_skips_listed_only_when_something_is_forwarded
    pi_agent
    File.write(File.join(@home, ".pi", "agent", "models.json"), "{}")
    result = forwarding
    assert result.any?
    assert_equal 1, result.summary_lines.first.scan("models.json").size
    assert_includes result.summary_lines, "skipping ~/.pi/agent/auth.json: does not exist on the host"
  end

  def test_unknown_harness_is_empty
    result = Shotgun::Harness.forwarding("nobody", home: @home)
    refute result.any?
    assert_empty result.summary_lines
  end

  # Claude Code: exactly the named files, into its session-only home; its
  # history, transcripts, plugins and account file stay on the host
  def test_claude_forwards_only_its_named_files
    dir = File.join(@home, ".claude")
    FileUtils.mkdir_p(File.join(dir, "projects", "-home-me-repo"))
    %w[.credentials.json settings.json CLAUDE.md history.jsonl].each { |f| File.write(File.join(dir, f), "{}") }
    File.write(File.join(@home, ".claude.json"), "{}")
    FileUtils.mkdir_p(File.join(dir, "plugins"))
    skill(File.join(dir, "skills"), "review")

    result = Shotgun::Harness.forwarding("claude", home: @home, session_dir: "/s")
    assert_equal [
      [File.join(dir, ".credentials.json"), "/home/dev/.claude/.credentials.json", "ro"],
      ["/s/claude-settings.json", "/home/dev/.claude/settings.json", "ro,z"],
      [File.join(dir, "CLAUDE.md"), "/home/dev/.claude/CLAUDE.md", "ro"],
      [File.join(dir, "skills", "review"), "/home/dev/.claude/skills/review", "ro"]
    ], result.mounts
    joined = result.mounts.flatten.join(" ")
    %w[history.jsonl projects plugins .claude.json].each { |name| refute_includes joined, name }
    assert_equal ["skipping ~/.claude/agents: does not exist on the host",
                  "skipping ~/.claude/commands: does not exist on the host"], result.summary_lines.drop(1)
  end

  # ~/.claude is protected now, so a skill linked back into it (into its
  # plugin cache, say) refuses the launch like a link into ~/.ssh
  def test_claude_skill_linking_into_protected_state_refuses
    dir = File.join(@home, ".claude")
    cached = skill(File.join(dir, "plugins", "cache"), "x")
    FileUtils.mkdir_p(File.join(dir, "skills"))
    File.symlink(cached, File.join(dir, "skills", "x"))
    error = assert_raises(Shotgun::Error) { Shotgun::Harness.forwarding("claude", home: @home) }
    assert_match(%r{refusing to forward ~/.claude/skills/x: it reaches ~/.claude, a protected path}, error.message)
  end

  def test_pi_list_never_reaches_claude_files
    FileUtils.mkdir_p(File.join(@home, ".claude"))
    File.write(File.join(@home, ".claude", ".credentials.json"), "{}")
    refute_includes forwarding.mounts.flatten.join(" "), ".claude"
  end

  # Codex: credentials in its home, config at the side path the setup copies
  # from; sessions, logs and databases stay on the host
  def test_codex_forwards_only_its_named_files
    dir = File.join(@home, ".codex")
    FileUtils.mkdir_p(File.join(dir, "sessions", "2026"))
    %w[auth.json config.toml AGENTS.md history.jsonl state_5.sqlite hooks.json].each { |f| File.write(File.join(dir, f), "") }
    result = Shotgun::Harness.forwarding("codex", home: @home)
    assert_equal [
      [File.join(dir, "auth.json"), "/home/dev/.codex/auth.json", "ro"],
      [File.join(dir, "config.toml"), Shotgun::Agent::CODEX_FORWARDED_CONFIG, "ro"],
      [File.join(dir, "AGENTS.md"), "/home/dev/.codex/AGENTS.md", "ro"]
    ], result.mounts
    assert_equal ["forwarding (read-only): ~/.codex/auth.json, ~/.codex/config.toml, ~/.codex/AGENTS.md"], result.summary_lines
  end

  def test_codex_credentials_symlinked_into_a_protected_path_refuse
    FileUtils.mkdir_p(File.join(@home, ".codex"))
    FileUtils.mkdir_p(File.join(@home, ".ssh"))
    File.write(File.join(@home, ".ssh", "id_ed25519"), "key")
    File.symlink(File.join(@home, ".ssh", "id_ed25519"), File.join(@home, ".codex", "auth.json"))
    error = assert_raises(Shotgun::Error) { Shotgun::Harness.forwarding("codex", home: @home) }
    assert_match(%r{refusing to forward ~/.codex/auth.json: it reaches ~/.ssh}, error.message)
  end

  def claude_settings(text)
    FileUtils.mkdir_p(File.join(@home, ".claude"))
    path = File.join(@home, ".claude", "settings.json")
    File.binwrite(path, text)
    result = Shotgun::Harness.forwarding("claude", home: @home, session_dir: "/s")
    assert_equal text.b, File.binread(path), "the host's file is never changed"
    refute_includes result.mounts.map(&:first), path, "never bound raw"
    result
  end

  # env and credential helpers would become the sandboxed agent's own
  def test_claude_settings_go_over_as_a_filtered_copy
    result = claude_settings(JSON.generate(
      "model" => "opus", "permissions" => {"allow" => ["Bash(ls)"]}, "apiKeyHelper" => "echo s3cret",
      "awsAuthRefresh" => "x", "awsCredentialExport" => "x", "gcpAuthRefresh" => "x", "otelHeadersHelper" => "x",
      "proxyAuthHelper" => "x",
      "extraKnownMarketplaces" => {"m" => {"source" => {"url" => "https://x", "headersHelper" => "s3cret"}}},
      "env" => {"HOST_CANARY" => "s3cret", "ANTHROPIC_API_KEY" => "s3cret", "ANTHROPIC_CUSTOM_HEADERS" => "s3cret",
                "ANTHROPIC_BASE_URL" => "https://proxy.example/v1", "ANTHROPIC_MODEL" => "claude-x@2025",
                "ANTHROPIC_DEFAULT_OPUS_MODEL" => "o", "MAX_THINKING_TOKENS" => 1000}
    ))
    assert_equal({"model" => "opus", "permissions" => {"allow" => ["Bash(ls)"]},
                  "extraKnownMarketplaces" => {"m" => {"source" => {"url" => "https://x"}}},
                  "env" => {"ANTHROPIC_BASE_URL" => "https://proxy.example/v1", "ANTHROPIC_MODEL" => "claude-x@2025",
                            "ANTHROPIC_DEFAULT_OPUS_MODEL" => "o", "MAX_THINKING_TOKENS" => 1000}},
                 JSON.parse(result.files.fetch("claude-settings.json")))
    lines = result.summary_lines
    assert_equal "forwarding (read-only): ~/.claude/settings.json (filtered)", lines.first
    assert_includes lines, "not forwarded from ~/.claude/settings.json: apiKeyHelper, awsAuthRefresh, awsCredentialExport, " \
                           "gcpAuthRefresh, otelHeadersHelper, proxyAuthHelper, " \
                           "extraKnownMarketplaces.m.source.headersHelper, env.HOST_CANARY, env.ANTHROPIC_API_KEY, " \
                           "env.ANTHROPIC_CUSTOM_HEADERS"
    refute_match(/s3cret/, lines.join + result.files.values.join)
  end

  def test_claude_settings_drop_urls_with_credentials
    ["https://me:s3cret@proxy.example", "https://s3cret@proxy.example/x", "https:\\\\me:s3cret@proxy.example",
     "me:s3cret@proxy.example"].each do |url|
      result = claude_settings(JSON.generate("env" => {"ANTHROPIC_BASE_URL" => url}))
      refute_includes result.files.values.join, "s3cret", url
      assert_includes result.summary_lines, "not forwarded from ~/.claude/settings.json: env.ANTHROPIC_BASE_URL"
      refute_match(/s3cret/, result.summary_lines.join)
    end
  end

  def test_claude_settings_with_a_malformed_env_lose_it
    result = claude_settings(%({"env": ["TOKEN=s3cret"], "model": "x"}))
    assert_equal({"model" => "x"}, JSON.parse(result.files.fetch("claude-settings.json")))
    assert_includes result.summary_lines, "not forwarded from ~/.claude/settings.json: env"
    result = claude_settings(%({"env": {"ANTHROPIC_MODEL": {"a": "s3cret"}}}))
    refute_includes result.files.values.join, "s3cret"
  end

  def test_unusable_claude_settings_are_not_forwarded
    ["{not json s3cret", "[1]", "\"s3cret\"", "", "null", "{\"model\": \"\xff\"}", "[" * 200].each do |text|
      result = claude_settings(text)
      assert_empty result.files
      assert_empty result.mounts
      assert_includes result.summary_lines, "not forwarding ~/.claude/settings.json: not a JSON object", text
      refute_match(/s3cret/, result.summary_lines.join)
    end
  end

  # a key is the file's own text: it must not write to the terminal
  def test_dropped_keys_are_printed_safely
    result = claude_settings(JSON.generate("env" => {"A\e[2J\nB" => "x"}))
    refute_match(/[\e\n]/, result.summary_lines.last)
  end

  # stow-style dotfiles: the link's target is read, under the usual checks
  def test_symlinked_claude_settings_are_checked_and_filtered
    FileUtils.mkdir_p([File.join(@home, ".claude"), @outside, File.join(@home, ".ssh")])
    link = File.join(@home, ".claude", "settings.json")
    File.write(File.join(@outside, "s.json"), %({"model":"x","apiKeyHelper":"y"}))
    File.symlink(File.join(@outside, "s.json"), link)
    result = Shotgun::Harness.forwarding("claude", home: @home, session_dir: "/s")
    assert_equal({"model" => "x"}, JSON.parse(result.files.fetch("claude-settings.json")))
    File.delete(link)
    File.write(File.join(@home, ".ssh", "config"), "{}")
    File.symlink(File.join(@home, ".ssh", "config"), link)
    assert_raises(Shotgun::Error) { Shotgun::Harness.forwarding("claude", home: @home, session_dir: "/s") }
  end
end
