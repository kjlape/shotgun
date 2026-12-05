require_relative "error"
require_relative "paths"
require_relative "agent"

# Vetted host harness configuration forwarded into the sandbox.
#
# Keyed by agent name (Agent::BUILTIN): only the launched agent's list is
# forwarded, so choosing Claude Code or Codex forwards none of pi's config
# and vice versa. pi is the default agent.
#
# Vetted (audit of the host's ~/.pi/agent and ~/.agents, 2026-09-27):
#   forwarded, read-only:
#     models.json    provider/model definitions — without it the agent has no models
#     auth.json      API keys; the practicality concession, without it the
#                    agent cannot make any call at all (nor /login). A !command
#                    credential here would run inside the sandbox, not on the
#                    host — the sandbox cannot touch host secret managers.
#     settings.json  theme, default provider/model, enabledModels, packages
#                    (declarations only — package code lives in npm/, which
#                    is NOT forwarded; pi reinstalls into the sandbox)
#     skills/        both skill locations (~/.agents/skills per the agents
#                    spec and ~/.pi/agent/skills)
#     themes/ extensions/ prompts/  user resources
#   deliberately NOT forwarded:
#     sessions/            per-project history; the sandbox keeps its own on
#                          the state volume
#     npm/                 installed packages are executable extension code;
#                          pi reinstalls settings.json's packages into the
#                          sandbox's own npm dir on first launch, so nothing
#                          is lost by not shipping the host's binaries
#     trust.json           host repo paths; meaningless inside the sandbox
#     models-store.json    discovery cache that also caches refreshed Radius
#                          gateway tokens; regenerable, so it stays behind
#
# Claude Code ("claude"; audit of ~/.claude and ~/.claude.json, 2026-12-05,
# Claude Code 2.1.337). Its writable home is a session-only tmpfs at
# /home/dev/.claude (Agent), CLAUDE_CONFIG_DIR points there, and these sit
# inside it:
#   forwarded, read-only:
#     .credentials.json  the claude.ai OAuth tokens — the practicality
#                        concession, like pi's auth.json. It also holds the
#                        user's MCP server sign-ins (mcpOAuth); the file is
#                        forwarded whole or not at all. Read-only: a refresh
#                        the agent makes can't be saved (docs/profiles.md)
#     settings.json      model, permissions, env; hooks and statusLine
#                        commands in it name host paths that aren't there, so
#                        they fail inside the jail
#     CLAUDE.md          user instructions
#     skills/ agents/ commands/  user resources (per entry, like pi's skills)
#   deliberately NOT forwarded:
#     ~/.claude.json       account state, every project's history and trust
#                          decisions, MCP server definitions with their env
#                          secrets; the sandbox gets a minimal session-local
#                          one instead (onboarding done, /workspace trusted)
#     projects/ sessions/ history.jsonl file-history/ todos/ shell-snapshots/
#     session-env/ paste-cache/ debug/ backups/
#                          transcripts and history: the sandbox keeps its own,
#                          discarded at exit
#     plugins/ hooks/      executable code and its caches
#     cache/ statsig/ telemetry/ state/ daemon/ jobs/  caches and runtime state
#
# Codex ("codex"; audit of ~/.codex, 2026-12-05, Codex 0.174.0). Its home is
# a session-only tmpfs at /home/dev/.codex (Agent; CODEX_HOME):
#   forwarded, read-only:
#     auth.json     ChatGPT sign-in tokens or an API key — the practicality
#                   concession. Read-only: a refresh can't be saved
#     config.toml   model, provider, features. Bound at a side path
#                   (Agent::CODEX_FORWARDED_CONFIG) and copied into the home
#                   at start, because Codex writes its trust decision there;
#                   the copy is session-only. Its [projects] entries name
#                   host paths and are inert in the sandbox
#     AGENTS.md     user instructions
#   deliberately NOT forwarded:
#     sessions/ history.jsonl log/ *.sqlite (state, logs, memories, goals,
#     queue)        transcripts, history and their databases
#     models_cache.json installation_id .tmp/ tmp/ cache/  regenerable
#     plugins/ skills/ hooks.json and the scripts it names  executable code;
#                   Codex installs its own system skills into the home
#     auth.json.lock auth.lock  lock files
class Shotgun::Harness
  # host_rel: under the host's $HOME  container_abs: where it lands in the sandbox
  Entry = Struct.new(:host_rel, :container_abs, keyword_init: true)

  VETTED = {
    "pi" => [
      Entry.new(host_rel: ".pi/agent/models.json", container_abs: "/home/dev/.pi/agent/models.json"),
      Entry.new(host_rel: ".pi/agent/auth.json", container_abs: "/home/dev/.pi/agent/auth.json"),
      Entry.new(host_rel: ".pi/agent/settings.json", container_abs: "/home/dev/.pi/agent/settings.json"),
      Entry.new(host_rel: ".agents/skills", container_abs: "/home/dev/.agents/skills"),
      Entry.new(host_rel: ".pi/agent/skills", container_abs: "/home/dev/.pi/agent/skills"),
      Entry.new(host_rel: ".pi/agent/themes", container_abs: "/home/dev/.pi/agent/themes"),
      Entry.new(host_rel: ".pi/agent/extensions", container_abs: "/home/dev/.pi/agent/extensions"),
      Entry.new(host_rel: ".pi/agent/prompts", container_abs: "/home/dev/.pi/agent/prompts")
    ].freeze,
    "claude" => %w[.credentials.json settings.json CLAUDE.md skills agents commands].map do |name|
      Entry.new(host_rel: ".claude/#{name}", container_abs: "/home/dev/.claude/#{name}")
    end.freeze,
    "codex" => [
      Entry.new(host_rel: ".codex/auth.json", container_abs: "/home/dev/.codex/auth.json"),
      Entry.new(host_rel: ".codex/config.toml", container_abs: Shotgun::Agent::CODEX_FORWARDED_CONFIG),
      Entry.new(host_rel: ".codex/AGENTS.md", container_abs: "/home/dev/.codex/AGENTS.md")
    ].freeze
  }.freeze

  # @param harness [String]  @return [Array<String>] "~/…" labels of the
  #   agent's vetted paths, for the approval prompt
  def self.vetted_labels(harness)
    VETTED.fetch(harness, []).map { |entry| "~/#{entry.host_rel}" }
  end

  # mounts:    [[host, container, "ro"], ...] — feeds RepoLaunch#extra_mounts
  # forwarded: display names of what actually went over
  # missing:   vetted entries absent on the host
  Result = Struct.new(:mounts, :forwarded, :missing, keyword_init: true) do
    def any?
      !forwarded.empty?
    end

    # Summary lines for Plan: a "forwarding (read-only):" line plus per-entry
    # skips for what is absent. Empty when nothing is forwarded (a machine
    # without this agent's setup), so the summary stays quiet.
    def summary_lines
      return [] unless any?

      ["forwarding (read-only): #{forwarded.join(', ')}"] +
        missing.map { |m| "skipping #{m}: does not exist on the host" }
    end
  end

  # @param harness [String]  @param home [String, nil] host's $HOME (default: Paths.home)
  # @return [Result]
  # @raise [Shotgun::Error] if a vetted path or any symlink inside it resolves
  #   to $HOME, an ancestor of $HOME, or a protected path
  def self.forwarding(harness, home: nil)
    entries = VETTED.fetch(harness, nil)
    return Result.new(mounts: [], forwarded: [], missing: []) if entries.nil?

    home = Shotgun::Paths.home if home.nil?
    mounts = []
    forwarded = []
    missing = []
    entries.each do |entry|
      host = File.join(home, entry.host_rel)
      label = "~/#{entry.host_rel}"
      binds = binds_for(host, entry.container_abs, home, label)
      if binds.empty?
        missing << label
      else
        forwarded << display(host, label, binds)
        mounts.concat(binds)
      end
    end
    Result.new(mounts: mounts, forwarded: forwarded, missing: missing)
  end

  # Expands one vetted host path into read-only bind mounts. The vetted path
  # itself is the curated decision (it may deliberately live under ~/.pi); the
  # safety check applies to the dynamic part — symlinks. Directories are
  # expanded per top-level entry: skill entries on many machines are
  # stow-style symlinks, and binding the directory itself would forward only
  # dangling links. Each symlink's resolved target is re-checked against the
  # same home/protected rules as .pi-sandbox paths, so a link reaching
  # ~/.ssh refuses the launch.
  # @return [Array<Array(String, String, String)>] [[host, container, "ro"], ...]
  def self.binds_for(host, container, home, label)
    return [] unless File.exist?(host)

    if File.symlink?(host)
      real = File.realpath(host)
      check_target(real, home, label)
    else
      real = host
    end
    return [[real, container, "ro"]] if File.file?(host)

    names = Dir.children(host).sort
    return [[real, container, "ro"]] if names.empty?

    names.filter_map do |name|
      src = File.join(host, name)
      next if File.symlink?(src) && !File.exist?(src) # dangling entry

      if File.symlink?(src)
        target = File.realpath(src)
        check_target(target, home, "#{label}/#{name}")
      else
        target = src
      end
      [target, File.join(container, name), "ro"]
    end
  end

  def self.display(host, label, binds)
    return label unless File.directory?(host)
    return label if Dir.children(host).empty?

    "#{label} (#{binds.size})"
  end

  # Raises when a symlinked location resolves somewhere the sandbox must not
  # see: $HOME or an ancestor of it, or a PROTECTED_DIRS path.
  def self.check_target(real, home, label)
    reason = Shotgun::Paths.home_exposure(real, home)
    raise Shotgun::Error, "harness: refusing to forward #{label}: it resolves to #{reason}" if reason

    hit = Shotgun::Paths.protected_hit(real, home)
    raise Shotgun::Error, "harness: refusing to forward #{label}: it reaches ~/#{hit}, a protected path" if hit
  end
end
