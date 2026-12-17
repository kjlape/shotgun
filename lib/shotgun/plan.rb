require_relative "error"

# request: the Approval::Request to approve before launch, nil when there is none
# record: the session's record (Session.new_record in git mode, else
#   Session.workspace_record), written by the CLI after approval and before
#   launch; every launch has one
# session: record in git mode; nil without git
# image: the image every profile argv runs — the .pi-sandbox image key, or the
#   per-repo tag derived from its containerfile key; nil (default image) without
#   either. Explicit metadata so the CLI pulls it without reverse-parsing argv.
# containerfile: when .pi-sandbox grants one, the exact-bytes snapshot the
#   approval covers — {path:, digest:, text:} (Images.snapshot); nil without
#   one. The CLI builds from it after Approval.check, and Images.build refuses
#   to run podman when the file's bytes no longer hash to :digest.
# repo_dir: the repo the plan is for, expanded — the repo-root build context
#   Images.build needs after approval.
# profile_change: the Approval::ProfileChange between the profile this repo
#   last launched with and the resolved one; nil when unchanged. The CLI
#   approves (or silently records) it with the request (Approval.check).
# egress: the Egress::Policy; when enabled, the CLI starts its network and
#   proxy right before launch and pins the proxy's address into argv
# agent: the Agent::Spec launched
# masked: the repo-relative paths covered by overlays (Mask.resolve)
# mounts: what argv mounts, as Lifecycle.mounts reports it
# session_id_given: the id came from --session-id (a clash refuses instead
#   of redrawing)
# state: the agent-state channel is on (StateBroker): argv mounts the
#   session's state dir, which the CLI creates right before launch
# limits: the Limits::Set the container runs under
# session_files: {name => content} of the session's own files argv mounts
#   (writable mask overlays, filtered config copies), which the CLI creates
#   right before launch (Paths.session_files)
# signing: the Signing::Key handed to the session; nil without signing = true
# allowed_profiles: --allow-profiles' set (Profile.allowed), nil when the
#   caller gave none; the resolved profile is in it (Plan.for refuses
#   otherwise)
# detected_profile: what detection said, before any pin
# profile_source: who chose `profile`: "--profile", ".pi-sandbox" or
#   "detected"
# git_source: who turned git mode on: "--git" (it wins when both ask) or
#   ".pi-sandbox"; nil outside git mode
# backend: the Backend module the launch runs on (--backend, the host's
#   choice); the summary names it
Plan = Struct.new(:profile, :argv, :summary, :request, :record, :session, :image, :containerfile,
                  :repo_dir, :profile_change, :egress, :agent, :masked, :mounts, :session_id_given,
                  :state, :allowed_profiles, :limits, :signing, :detected_profile, :profile_source, :git_source,
                  :session_files, :backend, keyword_init: true)

class Shotgun::Plan
  # Runs: Scan.repo_facts → Paths.validate_repo → GitTopology.verify! → Profile.detect → Override.load → Override.resolve
  # → Paths.expand_and_validate → Mask.resolve → Egress.resolve → Approval.request → Approval.profile_change → Paths.mounts → GitDir.mount → GitDir.guards → Sandbox (what the
  # sandbox may reach, in guarantees) → backend.render(sandbox) (the backend
  # turns it into argv for the profile) → builds summary lines in pitch order.
  # @param repo_dir [String]  @param args [Array<String>] argv to run inside
  # Plan.for only reports the request and the profile change against the
  # profile the repo last launched with; the caller approves them
  # (Approval.check), which also records the new profile.
  # Before anything is asked or mounted, GitTopology.verify! refuses a repo
  # whose git dir redirect (a main checkout's commondir, a linked worktree's
  # commondir not leading back to its common dir) could send host git to a
  # git dir an earlier session planted — in git mode too, since GitDir.head
  # and .identity run host git in the repo.
  # With git = true (repo profile only; Override.resolve refuses the rest) the
  # repo is bound read-only at /host, /workspace is a fresh session volume the
  # agent command first clones /host into, and GitDir.guards is skipped:
  # nothing it pins is writable. The session record is returned, not written,
  # so nothing lands on disk before approval.
  # A .pi-sandbox `image` key names the image every profile argv runs instead
  # of the default (Sandbox#image, which backend.render puts in argv); it is
  # shown as an `image: <name>` summary line right after the profile line and
  # returned on the Plan for the backend's pre-launch pull
  # (backend.prepare_image → Images.ensure_pulled).
  # It is not approval-gated.
  # A .pi-sandbox `containerfile` key instead builds a per-repo image from a
  # Containerfile in the repo. Planning stays podman-free: the Containerfile
  # is resolved inside the repo, its exact bytes hashed and contract-checked
  # (Images.snapshot — a broken file fails here, before any prompt), and the
  # deterministic per-repo tag (Images.repo_image) goes into argv and the
  # `image: <tag> (built from <key>)` summary line exactly like a named image.
  # Nothing is built: the snapshot rides on the request and the Plan, and the
  # ordering is request → approve → build → launch — the CLI approves the
  # request (Approval.check) and only then the backend builds
  # (backend.prepare_image → Images.build), rechecking the bytes against the
  # snapshot immediately before podman runs.
  # Secret files in the mounted tree (Mask.resolve: .env and friends, plus
  # .pi-sandbox `mask` patterns) are covered with empty read-only overlays in
  # every profile and in git mode (under /host there); each one is listed in
  # the summary. `unmask` patterns expose default matches and ride on the
  # approval request: masking narrows, exposing a secret is a grant. The empty file
  # they bind is created and vetted here (Paths.mask_source), like
  # GitDir.guards creates missing hooks dirs, so a dry run shows real argv.
  # The session's own files (a writable overlay over Claude Code's local
  # settings, the filtered copy of the host's) are only named here, under
  # Paths.session_files_path(id): their content rides on the Plan, so what
  # the summary says of it is what the CLI writes after the claim.
  # Ended, undelivered session records add a notice right after the profile
  # line, whether or not git = true is still set: records from earlier git
  # sessions still hold work.
  # The egress allowlist (Egress.resolve: .pi-sandbox [egress], or the
  # host-side --egress flag, which wins) puts the sandbox on a per-launch
  # internal network whose only way out is the proxy; planning only names the
  # network and lists the policy in the summary, and the backend creates both
  # after approval (backend.with_session_resources). Hosts .pi-sandbox adds
  # beyond --egress ride on the approval request (Egress::Policy#grants).
  # The agent (Agent: pi by default, or Claude Code / Codex from --agent)
  # decides what is forwarded (Harness, only that agent's vetted list) and
  # what runs: pi keeps the launch's args (or the image's CMD) untouched;
  # another agent's default command, or the args, run behind Agent.command's
  # wrapper (binary check, setup), inside git mode's setup when git = true.
  # With signing = true (git mode from git = true or --git; Override.resolve
  # refuses the rest)
  # the agent key (Signing.load) must exist and be unexpired, checked before
  # Approval.request so a headless launch gets exit 2, never 75. The clone
  # commits as the key's identity, not the host's (author and committer), and
  # signs with the key at backend.key_transport.key_path(id); argv gains the
  # transport's run flags (Sandbox#signing, which backend.render turns into
  # key_transport.args(id)). Planning only names them:
  # the backend creates the session's copy of the key after approval and
  # claim (backend.with_session_resources → KeyTransport.with_session) and
  # removes it when the session ends.
  # Every launch is a session (Session): its id is --session-id's, checked
  # for its charset and refused when any session already has it, or a fresh
  # Session.id; the container carries it as the Session::LABEL label, which
  # is how `shotgun sessions` and `shotgun stop` find it.
  # @param egress [Boolean] --egress was passed
  # @param agent [String, nil] --agent's value; nil: the default
  # With state = true (someone listens: --events, or a herdr pane) the
  # session's agent-state dir is mounted read-only at
  # StateBroker::SANDBOX_DIR; planning only names it (Paths.state_dir_path),
  # the CLI creates it after the record is claimed.
  # @param session_id [String, nil] --session-id's value; nil: generated
  # @param state [Boolean] turn the agent-state channel on
  # @param allow_profiles [Array<String>, nil] a supervisor's
  #   --allow-profiles (Profile.allowed); the resolved profile, detected,
  #   pinned by .pi-sandbox or by --profile, must be in it, checked right
  #   after resolution so nothing is asked, approved or mounted for a
  #   refused launch
  # @param profile_flag [String, nil] a supervisor's --profile: wins over a
  #   .pi-sandbox pin, refused unless it narrows the detected profile
  #   (Profile.narrowing!); needs no approval. A narrowing it causes is not
  #   recorded as the repo's launched profile (an interactive launch later
  #   isn't asked about widening back), a widening against the recorded one
  #   still asks.
  # @param git_flag [Boolean] a supervisor's --git: git mode from the host,
  #   which only narrows (the checkout read-only, the agent in a private
  #   clone), so it needs no approval and covers a .pi-sandbox git = true;
  #   refused off the repo profile like git = true
  # Resource limits (Limits.resolve) are on for every launch: the host's
  # flags win, .pi-sandbox [limits] can only lower the host-sized defaults
  # (a higher value is capped and the summary says so), so they need no
  # approval; the summary shows them and the CLI records them.
  # @param limits [Hash{String => String}] the host's --memory/--cpus/
  #   --pids-limit values by Limits key
  # @param host [Limits::Host, nil] what the defaults are sized from; nil:
  #   this machine (Limits.host)
  # @param running [#call] session ids still running (Session.running_ids);
  #   injected so tests needn't shell out to podman
  # @param backend [Module] the Backend to plan for (Backend.fetch!; the CLI
  #   has already checked it is available); its key transport carries a
  #   signing key
  # @return [Plan]
  # @raise [Shotgun::Error] on any validation failure — including a git dir
  #   redirect GitTopology.verify! refuses, or a
  #   Containerfile that escapes the repo, can't be read, or breaks the image
  #   contract, or a --session-id that is malformed or taken (in git mode,
  #   also when the repo still has its shotgun/<id> branch)
  # @raise [Shotgun::Profile::NotAllowed] when the resolved profile is outside
  #   allow_profiles
  # @raise [Shotgun::Refused] when --profile would widen, or git mode is
  #   asked for off the repo profile
  def self.for(repo_dir, args, egress: false, agent: nil, session_id: nil, state: false,
               allow_profiles: nil, limits: {}, host: nil, profile_flag: nil, git_flag: false,
               running: -> { Shotgun::Session.running_ids },
               backend: Shotgun::Backend.fetch!(Shotgun::Backend::DEFAULT))
    Shotgun::Agent.fetch(agent) if agent # a bad flag fails before anything is read
    if session_id
      Shotgun::Session.validate_id!(session_id)
      raise Shotgun::Error, "session id #{session_id} is already in use" if Shotgun::Session.taken?(session_id)
    end
    id = session_id || Shotgun::Session.id
    facts = Shotgun::Scan.repo_facts(repo_dir)
    Shotgun::Paths.validate_repo(repo_dir)
    override = Shotgun::Override.load(repo_dir)
    detected = Shotgun::Profile.detect(facts)
    Shotgun::Profile.narrowing!(profile_flag, detected) if profile_flag
    profile, raw_paths = Shotgun::Override.resolve(detected, override, profile_flag: profile_flag, git_flag: git_flag)
    Shotgun::Profile.restrict!(profile, allow_profiles,
                               why: profile_origin(profile, detected, override, facts, profile_flag))
    profile_source = if profile_flag then Shotgun::Profile::FLAG
                     elsif override.profile then Shotgun::Override::FILENAME
                     else "detected"
                     end
    git = git_flag || override.git
    git_source = if git_flag then "--git"
                 elsif override.git then Shotgun::Override::FILENAME
                 end
    extra_paths = Shotgun::Paths.expand_and_validate(repo_dir, raw_paths)
    abs = File.expand_path(repo_dir)
    # before Approval.request: no approval can create a key, so headless exits 2, not 75
    today = Date.today
    signing_key = signing_key!(abs, today: today) if override.signing
    transport = backend.key_transport
    Shotgun::GitTopology.verify!(abs)
    containerfile = override.containerfile && Shotgun::Images.snapshot(abs, override.containerfile)
    # secrets in the mounted tree (the working tree, or /host in git mode)
    masks = Shotgun::Mask.resolve(abs, mask: override.mask || [], unmask: override.unmask || [])
    # --agent is the host's choice; .pi-sandbox's (agent-editable) choice of
    # anything but pi forwards that agent's credentials, so it is a grant
    spec = Shotgun::Agent.fetch(agent || override.agent || Shotgun::Agent::DEFAULT)
    agent_source = agent ? "--agent" : (override.agent && Shotgun::Override::FILENAME)
    agent_grant = spec.name if agent.nil? && spec.name != Shotgun::Agent::DEFAULT
    policy = Shotgun::Egress.resolve(override.egress, flag: egress, agent: spec)
    resources = Shotgun::Limits.resolve(config: override.limits, flags: limits, host: host || Shotgun::Limits.host)
    # before Approval.request: a launch the backend can't keep is refused,
    # never approved and never quietly weakened (D4-D6)
    Shotgun::Backend::Guarantees.check!(backend, Shotgun::Backend::Guarantees.required(
      profile: profile, git: git, masked: masks.masked.any?, egress: policy.enabled,
      limits_set: !limits.empty? || !override.limits.nil?,
      image_key: (override.image && "image") || (override.containerfile && "containerfile"),
      signing: override.signing
    ))
    request = Shotgun::Approval.request(repo_dir, detected: detected, profile: profile, raw: raw_paths,
                                                  hosts: extra_paths, git: override.git,
                                                  containerfile: containerfile,
                                                  unmask: override.unmask || [], exposed: masks.exposed,
                                                  egress: policy.grants, agent: agent_grant,
                                                  signing: override.signing,
                                                  profile_flag: !profile_flag.nil?, git_flag: git_flag)
    profile_change = Shotgun::Approval.profile_change(repo_dir, profile: profile, facts: facts)
    # a supervisor's narrowing is this launch's, not the repo's new baseline
    profile_change = nil if profile_flag && profile_change && !profile_change.wider?
    mounts, skipped = Shotgun::Paths.mounts(raw_paths, extra_paths)
    files_dir = Shotgun::Paths.session_files_path(id)
    forward = Shotgun::Harness.forwarding(spec.name, session_dir: files_dir)
    session_files = forward.files.merge(Shotgun::Mask.place_overlays(masks.masked, files_dir))
    agent_command = Shotgun::Agent.command(spec, args, state: state,
                                                       default_image: override.image.nil? && containerfile.nil?)
    if git
      if session_id && Shotgun::Session.branch_taken?(abs, session_id)
        raise Shotgun::Session::Taken, "session id #{session_id} is already in use: branch " \
                                       "#{Shotgun::Session.branch(session_id)} exists in #{abs}"
      end
      git_mount = Shotgun::GitDir.mount(abs, root: "/host")
      git_guards = []
      base = Shotgun::GitDir.head(abs)
      # a signing clone commits as the agent identity, author and committer
      identity = signing_key ? {name: signing_key.name, email: signing_key.email} : Shotgun::GitDir.identity(abs)
      session = Shotgun::Session.new_record(abs, id: id, base: base)
      command = Shotgun::Session.setup_command(id: id, base: base, name: identity[:name],
                                               email: identity[:email], command: agent_command,
                                               signing: (signing_key && {key_path: transport.key_path(id)}))
    else
      git_mount = Shotgun::GitDir.mount(abs)
      git_guards = Shotgun::GitDir.guards(abs)
      command = agent_command
    end
    record = session || Shotgun::Session.workspace_record(abs, id: id)

    # planning never shells out to podman: the tag the CLI will build after
    # approval is deterministic (repo_image), so argv and summary can name it
    # before any build happens
    built_image = containerfile && Shotgun::Images.repo_image(abs)

    mask_source = Shotgun::Paths.mask_source if masks.masked.any? { |entry| !entry.dir && !entry.writable }

    sandbox = Shotgun::Sandbox::Spec.new(
      session_id: id,
      workspace: Shotgun::Sandbox::Workspace.new(repo: abs, git: !session.nil?, handle: session&.fetch("volume")),
      agent_state_repo: abs,
      binds: Shotgun::Sandbox.binds(mounts: mounts, git_mount: git_mount, guards: git_guards,
                                    forward: forward.mounts, git: !session.nil?, session_files: files_dir),
      masks: masks.masked,
      mask_source: mask_source,
      egress: policy,
      agent: spec,
      state_dir: (Shotgun::Paths.state_dir_path(id) if state),
      limits: resources,
      signing: !signing_key.nil?,
      nested_engine: Shotgun::Profile::GRANTS.fetch(profile).include?(:nested_engine),
      gui: Shotgun::Profile::GRANTS.fetch(profile).include?(:wayland),
      command: command,
      image: override.image || built_image
    )

    argv = backend.render(sandbox)
    extra_summary = [
      *(["wayland socket: #{ENV.fetch("WAYLAND_DISPLAY", "?")} (gui is weaker by design — see docs)"] if sandbox.gui),
      *backend.engine_summary_lines(sandbox)
    ]

    image_line =
      if override.image
        "image: #{override.image}"
      elsif built_image
        "image: #{built_image} (built from #{override.containerfile})"
      end

    pending, held_back = Shotgun::Session.pending_counts(Shotgun::Session.dir(abs), running: running)
    summary = [
      (profile_flag ? "profile: #{profile} (#{Shotgun::Profile::FLAG}; detected: #{detected})" : "detected profile: #{profile}"),
      "backend: #{backend.label}",
      *(["allowed profiles: #{allow_profiles.join(", ")} (--allow-profiles)"] if allow_profiles),
      *([image_line] if image_line),
      *(["agent: #{spec.name} (#{agent_source})"] if agent_source),
      *([pending_notice(pending)] if pending > 0),
      *([held_notice(held_back)] if held_back > 0),
      *extra_summary,
      *(["git mode: on (#{git_source})"] if git_source),
      *(if session
          ["read-only: #{abs} → /host",
           "private clone: session #{session["id"]} → /workspace (branch #{session["branch"]})",
           *signing_lines(signing_key, policy, today)]
        else
          ["session: #{id}", "mounting: #{abs} → /workspace"]
        end),
      *mounts.map { |host, target| "mounting: #{host} → #{target}" },
      *(["#{session ? "read-only" : "mounting"}: #{git_mount[0]} → #{git_mount[1]} (git worktree)"] if git_mount),
      *(["read-only: git hooks, config and core.hooksPath dir"] if git_guards.any?),
      *skipped.map { |entry| "skipping #{entry}: does not exist on the host" },
      *Shotgun::Mask.summary_lines(masks),
      *forward.summary_lines,
      *(["agent home: #{spec.home} (writable, this session only)"] if spec.home),
      *Shotgun::Egress.summary_lines(policy),
      *(["agent status reports: on (write-only: working, blocked or idle, this session only)"] if state),
      Shotgun::Limits.summary_line(resources),
      backend.state_summary_line(sandbox),
      "approvals: off",
      "launching agent…"
    ]

    image = override.image || built_image
    Plan.new(profile: profile, argv: argv, summary: summary, request: request, record: record, session: session,
             image: image, containerfile: containerfile, repo_dir: abs,
             profile_change: profile_change, egress: policy, agent: spec,
             masked: masks.masked.map { |e| e.dir ? "#{e.rel}/" : e.rel },
             mounts: backend.mounts_report(sandbox, argv),
             session_id_given: !session_id.nil?, state: state, allowed_profiles: allow_profiles, limits: resources,
             signing: signing_key, detected_profile: detected, profile_source: profile_source, git_source: git_source,
             backend: backend, session_files: session_files)
  end

  # The agent key a signing launch hands the session.
  # @return [Shotgun::Signing::Key]
  # @raise [Shotgun::SigningRefused] with no key or an expired one
  def self.signing_key!(repo, today:)
    key = Shotgun::Signing.load
    unless key
      raise Shotgun::SigningRefused.new("#{Shotgun::Override::FILENAME} sets signing = true but there is no agent " \
                                        "signing key (create one: shotgun signing create --name NAME --email EMAIL)",
                                        reason: "signing_key_missing", repo: repo)
    end
    if key.expired?(today)
      raise Shotgun::SigningRefused.new("#{Shotgun::Override::FILENAME} sets signing = true but the agent signing " \
                                        "key expired on #{key.expires} (run shotgun signing remove, then " \
                                        "shotgun signing create --name NAME --email EMAIL)",
                                        reason: "signing_key_expired", repo: repo, expires: key.expires)
    end
    key
  end
  private_class_method :signing_key!

  # @return [Array<String>] the summary's signing lines; none without a key
  def self.signing_lines(key, policy, today)
    return [] unless key

    ["signing: #{key.summary(today)}",
     *("signing: egress is open, so the key can be copied out of this session; --egress or .pi-sandbox [egress] narrows that" unless policy.enabled)]
  end
  private_class_method :signing_lines

  # Where a resolved profile came from, for a refusal message.
  # @return [String] ".pi-sandbox pins it", "detected from compose.yml", ...
  def self.profile_origin(profile, detected, override, facts, profile_flag = nil)
    return "#{Shotgun::Profile::FLAG} pins it" if profile_flag
    return "#{Shotgun::Override::FILENAME} pins it" if override.profile && override.profile != detected

    markers = [*(Array(facts.compose_markers) if Shotgun::Profile::GRANTS.fetch(profile).include?(:nested_engine)),
               *(Array(facts.gui_markers) if Shotgun::Profile::GRANTS.fetch(profile).include?(:wayland))]
    markers.empty? ? "detected" : "detected from #{markers.join(", ")}"
  end
  private_class_method :profile_origin

  # A hint only: launch never delivers or prompts because of it.
  # @param count [Integer] > 0  @return [String]
  def self.pending_notice(count)
    "#{count} completed session#{"s" unless count == 1} awaiting delivery — run `shotgun deliver`"
  end

  # Sessions `shotgun deliver` last held back. Worded so it promises nothing:
  # deliver can't land them until the workspace is resolved.
  # @param count [Integer] > 0  @return [String]
  def self.held_notice(count)
    "#{count} session#{"s" unless count == 1} held back by `shotgun deliver` (uncommitted or uninspectable work) — resolve in the workspace, then rerun it"
  end
end
