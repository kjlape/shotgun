require_relative "error"

# request: the Approval::Request to approve before launch, nil when there is none
# session: git mode's Session.new_record, written by the CLI before launch; nil without git
Plan = Struct.new(:profile, :argv, :summary, :request, :session, keyword_init: true)

class Shotgun::Plan
  # Runs: Scan.repo_facts → Paths.validate_repo → Profile.detect → Override.load → Override.resolve
  # → Paths.expand_and_validate → Approval.request → Paths.mounts → GitDir.mount → GitDir.guards → dispatch to Launch.podman_args /
  # ComposeLaunch.compose_args / GUILaunch.gui_args / ComposeLaunch.gui_compose_args
  # → builds summary lines in pitch order.
  # @param repo_dir [String]  @param args [Array<String>] argv to run inside
  # Plan.for only reports the request; the caller approves it (Approval.check).
  # With git = true (repo profile only; Override.resolve refuses the rest) the
  # repo is bound read-only at /host, /workspace is a fresh session volume the
  # agent command first clones /host into, and GitDir.guards is skipped:
  # nothing it pins is writable. The session record is returned, not written,
  # so nothing lands on disk before approval.
  # @return [Plan]
  # @raise [Shotgun::Error] on any validation failure
  def self.for(repo_dir, args)
    facts = Shotgun::Scan.repo_facts(repo_dir)
    Shotgun::Paths.validate_repo(repo_dir)
    override = Shotgun::Override.load(repo_dir)
    detected = Shotgun::Profile.detect(facts)
    profile, raw_paths = Shotgun::Override.resolve(detected, override)
    extra_paths = Shotgun::Paths.expand_and_validate(repo_dir, raw_paths)
    request = Shotgun::Approval.request(repo_dir, detected: detected, profile: profile, raw: raw_paths,
                                                  hosts: extra_paths, git: override.git)
    mounts, skipped = Shotgun::Paths.mounts(raw_paths, extra_paths)
    forward = Shotgun::Harness.forwarding(Shotgun::Harness::AGENT)
    abs = File.expand_path(repo_dir)
    if override.git
      git_mount = Shotgun::GitDir.mount(abs, root: "/host")
      git_mount &&= [*git_mount, "ro,z"]
      git_guards = []
      id = Shotgun::Session.id
      base = Shotgun::GitDir.head(abs)
      identity = Shotgun::GitDir.identity(abs)
      session = Shotgun::Session.new_record(abs, id: id, base: base)
      command = Shotgun::Session.setup_command(id: id, base: base, name: identity[:name],
                                               email: identity[:email], command: args)
    else
      git_mount = Shotgun::GitDir.mount(abs)
      git_guards = Shotgun::GitDir.guards(abs)
      command = args
    end

    launch = RepoLaunch.new(
      repo_dir: abs,
      state_volume: Shotgun::Slug.state_volume(abs),
      image: nil,
      command: command,
      extra_mounts: [*mounts, *([git_mount] if git_mount), *git_guards, *forward.mounts],
      workspace_volume: session&.fetch("volume"),
      labels: session && {Shotgun::Session::LABEL => session["id"]}
    )

    argv, extra_summary =
      case profile
      when "repo"
        [Shotgun::Launch.podman_args(launch), []]
      when "compose"
        [Shotgun::ComposeLaunch.compose_args(launch), ["nested engine: podman (in-sandbox)"]]
      when "gui"
        [Shotgun::GUILaunch.gui_args(GUILaunch.new(repo_launch: launch, wayland_display: nil, xdg_runtime_dir: nil, allow_x11: false)),
         ["wayland socket: #{ENV.fetch("WAYLAND_DISPLAY", "?")} (gui is weaker by design — see docs)"]]
      when "gui-compose"
        [Shotgun::ComposeLaunch.gui_compose_args(GUILaunch.new(repo_launch: launch, wayland_display: nil, xdg_runtime_dir: nil, allow_x11: false)),
         ["wayland socket: #{ENV.fetch("WAYLAND_DISPLAY", "?")} (gui is weaker by design — see docs)",
          "nested engine: podman (in-sandbox)"]]
      end

    summary = [
      "detected profile: #{profile}",
      *extra_summary,
      *(if session
          ["read-only: #{abs} → /host",
           "private clone: session #{session["id"]} → /workspace (branch #{session["branch"]})"]
        else
          ["mounting: #{abs} → /workspace"]
        end),
      *mounts.map { |host, target| "mounting: #{host} → #{target}" },
      *(["#{session ? "read-only" : "mounting"}: #{git_mount[0]} → #{git_mount[1]} (git worktree)"] if git_mount),
      *(["read-only: git hooks and config"] if git_guards.any?),
      *skipped.map { |entry| "skipping #{entry}: does not exist on the host" },
      *forward.summary_lines,
      "agent state: #{launch.state_volume}",
      "approvals: off",
      "launching agent…"
    ]

    Plan.new(profile: profile, argv: argv, summary: summary, request: request, session: session)
  end
end
