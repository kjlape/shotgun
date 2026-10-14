require_relative "error"

# request: the Approval::Request to approve before launch, nil when there is none
# session: git mode's Session.new_record, written by the CLI before launch; nil without git
# image: the image every profile argv runs — the .pi-sandbox image key, or the
#   per-repo tag built from its containerfile key; nil (default image) without
#   either. Explicit metadata so the CLI pulls it without reverse-parsing argv.
# containerfile: the .pi-sandbox containerfile key (repo-relative path) the
#   image was built from; nil without one. Additive metadata for the approval
#   slice (03), which moves the build after the approval — the CLI must not
#   recover it by parsing argv.
Plan = Struct.new(:profile, :argv, :summary, :request, :session, :image, :containerfile,
                  keyword_init: true)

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
  # A .pi-sandbox `image` key names the image every profile argv runs instead
  # of the default (Launch/ComposeLaunch/GUILaunch slot launch.image in); it is
  # shown as an `image: <name>` summary line right after the profile line and
  # returned on the Plan for the CLI's pre-launch pull (Images.ensure_pulled).
  # It is not approval-gated.
  # A .pi-sandbox `containerfile` key instead builds a per-repo image from a
  # Containerfile in the repo (Images.build, which checks the image contract
  # first) and slots the resulting tag in exactly the same places, with an
  # `image: <tag> (built from <key>)` summary line. A build failure raises
  # Shotgun::Error — no launch, no partial state. The build is approval-gated
  # in slice 03; until then it runs here, and the CLI passes DRY_RUN_BUILD
  # under SHOTGUN_NO_LAUNCH so planning stays side-effect-free.
  # Ended, undelivered session records add a notice right after the profile
  # line, whether or not git = true is still set: records from earlier git
  # sessions still hold work.
  # @param running [#call] session ids still running (Session.running_ids);
  #   injected so tests needn't shell out to podman
  # @param build [#call(String, String) -> String] the containerfile build
  #   seam: (repo_dir, rel_path) → image tag. Defaults to Images.build; tests
  #   stub it, and the dry run passes DRY_RUN_BUILD.
  # @return [Plan]
  # @raise [Shotgun::Error] on any validation failure, or from the build
  def self.for(repo_dir, args, running: -> { Shotgun::Session.running_ids },
               build: DEFAULT_BUILD)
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

    # build before argv construction: every profile layer slots the image in
    built_image = override.containerfile && build.(abs, override.containerfile)

    launch = RepoLaunch.new(
      repo_dir: abs,
      state_volume: Shotgun::Slug.state_volume(abs),
      image: override.image || built_image,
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

    image_line =
      if override.image
        "image: #{override.image}"
      elsif built_image
        "image: #{built_image} (built from #{override.containerfile})"
      end

    pending = Shotgun::Session.pending_count(Shotgun::Session.dir(abs), running: running)
    summary = [
      "detected profile: #{profile}",
      *([image_line] if image_line),
      *([pending_notice(pending)] if pending > 0),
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

    Plan.new(profile: profile, argv: argv, summary: summary, request: request, session: session,
             image: override.image || built_image, containerfile: override.containerfile)
  end

  # The build seam Plan.for uses by default: Images.build, resolved at call
  # time so tests and the dry run can inject their own.
  DEFAULT_BUILD = ->(repo_dir, rel_path) { Shotgun::Images.build(repo_dir, rel_path) }

  # The dry run's build seam (SHOTGUN_NO_LAUNCH): checks the Containerfile
  # contract — a pure text check, no podman — and derives the tag a build
  # would produce, without building. Slice 03 moves the real build after the
  # approval and gets rid of the need for this.
  DRY_RUN_BUILD = lambda { |repo_dir, rel_path|
    Shotgun::Images.preflight(repo_dir, rel_path)
    Shotgun::Images.repo_image(repo_dir)
  }

  # A hint only: launch never delivers or prompts because of it.
  # @param count [Integer] > 0  @return [String]
  def self.pending_notice(count)
    "#{count} completed session#{"s" unless count == 1} awaiting delivery — run `shotgun deliver`"
  end
end
