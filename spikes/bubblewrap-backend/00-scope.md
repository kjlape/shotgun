# Spike: bubblewrap backend behind a runtime adapter

Scope for exploring a second shotgun backend (bubblewrap) that shares a
sandbox-adapter abstraction with the podman one. Follows the
`spikes/herdr-interface` pattern: throwaway probe code under `spikes/bubblewrap-backend/probe/`,
findings in `findings.md`, no product code. This is exploration, not a slice —
a pitch/slices cycle comes later if the spike answers favorably.

## Motivation

Bubblewrap constrains the *existing* host environment (no image, no
Containerfile, millisecond startup, `--ro-bind` whitelist by construction).
That removes shotgun's image-pull/build maintenance burden and matches the
"clone my workstation, whitelist home bits" use case. It is also a weaker
boundary than rootless podman (no UID remap, no image provenance), so the
spike must answer not just *can it* but *what guarantee is lost*, so the
pitch can say honestly what each backend promises (docs/profiles.md will
need a bwrap section if this lands).

## Decisions already made (inputs to the spike, not open questions)

- **compose and gui profiles must work under bwrap if possible** — the
  spike probes socket/device binds for them rather than refusing; refusal
  is only acceptable if a probe shows a guarantee cannot be kept.
- **Session state in git mode uses git worktrees**, not named volumes or
  plain dirs — podman's `Session.volume` mechanism is not carried over;
  the spike validates deliver/teardown against a worktree, not alternatives.
- **Backend selection is the host-side `--backend bwrap` flag** (default
  podman), with `--allow-backends` for supervisors, as in
  [pitches/archive/backend-seam.md](../../pitches/backend-seam.md). `.pi-sandbox`
  never selects a backend: it is agent-writable, and bwrap is a weaker
  boundary. The spike only confirms the plumbing point in the CLI/`Plan`,
  not `.pi-sandbox`/env alternatives.
- **Session worktrees are materialized by reflink seeding, not plain
  checkouts** — following the pi-cowboy pattern (see "Session state
  mechanism" below): probe-first, fall back to a plain checkout when the
  volume cannot reflink.

## Session state mechanism (pi-cowboy pattern, reference)

Observed in `~/.pi/agent/npm/node_modules/pi-cowboy/dist/`
(`chunk-D7UZYABH.js`, `CowCloneMaterializer` / `defaultCowCloneDeps`).
The spike adopts this shape for the bwrap backend's session state:

1. `git worktree add --no-checkout` for the session; materialize manually.
2. Parent clean → reflink-clone every top-level entry except `.git`
   (skipping any path that contains or is contained by the worktree).
   Parent dirty → seed only the **ignored paths** from
   `git status --ignored --porcelain -z` (`!!` entries), then a normal
   checkout of HEAD fills tracked files. That is the repo-side analogue
   of the podman volume: a writable-but-untill-written-shared copy of
   `node_modules` and friends, costing no disk until the agent writes.
3. Per-entry CoW on Linux: `cp -P --reflink=always -R`. Before any real
   clone, a **probe** (create a scratch file in the worktree, reflink it,
   clean up) decides whether the volume supports reflink at all; if not,
   **fall back to a plain `git reset --hard HEAD` checkout** — CoW is an
   optimization with a verified fast path, never a hard dependency.
4. **Verify after materializing**: compare tracked
   (`git diff --name-only -z`) and untracked (`ls-files --others -z`)
   path lists between parent and worktree (minus overlapping paths); fail
   loudly on mismatch. This verify-step shape is also the model for Q2's
   posture checks: diff what the podman sandbox exposes against what the
   bwrap sandbox exposes, and refuse the bwrap argv on any widening.
5. Refusals the pattern already carries, worth keeping: worktree is or
   contains the main checkout; gitdir outside the repo; malformed worktree
   marker.

Spike questions about the pattern itself: does `cp --reflink=always`
work on this machine's filesystems (probe); does a worktree checked-out
branch interact with `Deliver.create_branches` (the podman volume clone
is detached-HEAD); is the parent-checkout race (worktree seeded while the
parent is being edited) acceptable for a session lifetime, or does the
bwrap backend snapshot at one instant and record that in the session
record?

## Questions the spike must answer

### Q1 — Adapter seam: where does podman actually leak through?

Inventory every podman-shaped decision in `lib/shotgun/` and classify it:
backend-generic (fits an adapter interface), backend-specific (stays in a
Podman adapter), or load-bearing for podman only.

Known touchpoints to classify (verify each against current code):

| Site | What it assumes |
|---|---|
| `Launch.podman_args` | argv head `podman run`, `-v host:ctr:opts` mount syntax, `:z` SELinux labels, `--userns=keep-id:uid=65535`, `-w /workspace`, image-or-ID positional |
| `RepoLaunch` struct | carries `image` and mount triples — is this backend-neutral already, or does bwrap need different fields (tmpfs entries, env)? |
| `Runner.run` | `--name` inserted after `run`; teardown is `podman stop` by name; the PID-1-vs-SIGHUP story |
| `Images` (ensure_pulled/build/verify/snapshot) | pull/build/inspect are podman concepts; bwrap has no images — is the whole module adapter-gated? What replaces image verification (uid/gid/workdir contract) on bwrap? |
| `ComposeLaunch`, `GUILaunch` | compose file volume syntax, Wayland/X11 socket binds — podman-shaped; the spike probes the same mounts as bwrap binds rather than refusing |
| `Session.volume` / git mode | named podman volume as `/workspace` CoW state — decided: bwrap uses a **git worktree + reflink seeding** (pi-cowboy pattern, see "Session state mechanism" below); probe the worktree clone + commit + `shotgun deliver` round-trip and that `Session.setup_command` can create it |
| `Session.running_ids` | `podman ps --filter label=…` — bwrap equivalent (probe: pgrep on a marker env, a pidfile under `Session.dir`, or declare git-mode "running" detection podman-only) |
| `Deliver` / `Clean` / `WorkspaceStatus` | `podman volume inspect --format {{.Mountpoint}}`, `podman volume rm` — with a worktree as state these collapse to host git operations; probe that `check_clone` + fetch work identically against a worktree |
| `Paths.mounts` triples with `"z"` | bwrap binds have no labels — adapter drops the option, or options become backend namespaced (`z` → `nil`) |
| `Harness.forwarding` | emits podman `-v` strings? or neutral triples? (check `binds_for`) |
| `Plan` pipeline + summary lines | where the argv builder is chosen; what `shotgun --help` and the summary print say about backend |

Deliverable: a table in `findings.md` — every touchpoint, classification,
and the adapter interface shape it implies (method list + signatures, e.g.
`Backend.launch_args(repo_launch)`, `Backend.teardown(name)`,
`Backend.running_ids`, `Backend.ensure_state_volume(...)`).

### Q2 — Can a bwrap argv reproduce the security posture without widening it?

Hard rule from AGENTS.md: never widen what the sandbox can see without a
matching check in `Paths`. The probe bwrap argv must be shown to satisfy
the same guarantees the podman one makes (docs/profiles.md per profile):

- repo (or session clone) is the **only writable host path**; `/host` ro in git mode
- no `$HOME`, no `Paths::PROTECTED_DIRS`, no host socket (gui profile: only the vetted socket paths)
- state dir mounted where podman mounts `/home/dev/.pi`
- extra mounts from `.pi-sandbox` honor ro/rw exactly as `Paths.expand_and_validate` vetted them

Probe method: take `Launch.podman_args` output for each profile on a probe
repo, hand-translate to bwrap (`--ro-bind /usr /usr`, `--ro-bind /lib*`,
selective `/etc`, `--tmpfs` for home/dev/proc equivalents, `--dev-bind` vs
`--dev`, `--share-net`, `--unshare-all`), run the same probes the podman
sandbox passes, and diff what the sandboxed process can actually see:

- `ls /home` / attempt to read `$HOME/.ssh`, `.aws`, `.config/herdr` (must fail/absent)
- write outside the repo (must fail)
- read `/etc/shadow` (must fail — proves the selective-/etc mount works)
- git mode: write under `/host` (must fail), clone + commit + `shotgun deliver` round-trip

Record the exact argv in `findings.md`; it becomes the pitch's evidence.

### Q3 — The gaps podman covers that bwrap doesn't

1. **compose and gui under bwrap (in scope)**: probe socket/device binds
   for Wayland/X11 and the compose-managed case against the same
   visibility rules (`Paths`-vetted paths only). If a socket bind cannot
   be done without widening `Paths`, that is a finding, not a build.
2. **UID/GID**: assumed a non-issue (bwrap runs as the invoking user —
   same-uid files, no keep-id mapping needed). Verify only that
   `Session.setup_command`'s git identity and the `/home/dev` path
   convention survive, and record what changes if `/home/dev` must become
   an adapter-set `$HOME`.
3. **State volume in git mode**: probe the **worktree + reflink seeding**
   mechanism above end to end: materialize the session worktree host-side,
   bind it rw at `/workspace`, the main checkout ro at `/host`, and confirm
   clone + commit + `shotgun deliver` round-trip, including the
   checked-out-branch vs detached-HEAD interaction with
   `Deliver.create_branches` and whether `shotgun clean` (podman volume
   rm today) collapses to `git worktree remove`.
4. **Terminal/teardown**: assumed to collapse (bwrap is a child process,
   not a container — signals propagate naturally, nothing to orphan).
   One probe to confirm Ctrl-C/EOF/window-resize behave, then move on.
5. **herdr integration (needs exploration)**: does herdr's agent
   detection still work when the pane command is `bwrap …` instead of
   `podman run …`? Probe the `HERDR_AGENT` hint path from the herdr spike,
   plus whether herdr's podman-detection manifests care about the wrapper
   shape.

### Q4 — Selection & UX

Decided: host-side `--backend bwrap` (podman default) and
`--allow-backends <name,…>` (repeats intersect; a backend outside the set
is refused with exit 2 before any prompt). Spike work is narrow: confirm
the CLI can parse the flags and `Plan` can thread the backend to the argv
builder, that unknown backend values are refused, and that a `.pi-sandbox`
`backend` key is still rejected as unknown (no repo-side selection).
One availability probe: `bwrap --version` plus unprivileged-userns
check (`sysctl kernel.unprivileged_userns_clone` on old hosts) so the
error message can be concrete.

## Method

- All probe code under `probe/`, run against throwaway repos made by
  `probe/setup.sh` (copy the herdr spike's pattern).
- Nothing mounts anything beyond what `Paths` already permits; probes
  that test refusals must use intentionally-invalid `.pi-sandbox` files
  and show shotgun refuses, never a widened argv in product code.
- `SHOTGUN_NO_LAUNCH=1` for argv diffing; real launches only in the probe
  repos, `--yolo`, no real credentials forwarded (skip
  `Harness.forwarding` real-model runs; a fake `auth.json` bind is enough
  to test the mount).

## Non-goals (rabbit holes to not fall into)

- Implementing the adapter in product code, refactoring `Launch`/`Runner`
  — the spike only names the seam and proves argvs by hand.
- bwrap image-less uid-65535 emulation, network
  egress policy on bwrap, SELinux label equivalence — flag as pitch/slice
  work or No Gos.
- Generalizing the worktree+reflink materializer into a reusable library
  or porting pi-cowboy's full dirty/checkout policy matrix — spike adopts
  the clean/seeded paths it needs and records the rest.
- Landlock/seccomp layering on top of bwrap — record as a possible
  follow-up pitch, one probe command at most.
- Portability beyond this machine (Debian/Fedora/Ubuntu userns policies);
  one availability probe, nothing more.
- Compose under bwrap beyond probing that the existing compose profile's
  mounts can be expressed as bwrap binds — no compose-file translation
  design work in the spike.

## Done when

- `findings.md` answers Q1–Q4 with observed evidence (argvs, transcripts,
  refusal transcripts), ends with a recommendation: adapter interface
  shape, whether a pitch is warranted, and what the bwrap backend can
  honestly promise per profile — including compose and gui if the probes
  succeeded, or the specific guarantee that blocks them if not.
- Every claim about visibility/isolation is backed by a transcript of a
  command run inside the probe sandbox.
- No files outside `spikes/bubblewrap-backend/` (and `worktrees/` if the
  spike runs from a worktree) changed; `git status` on master confirms.
- Timebox: one working day; if Q2's posture diff shows any host path
  reachable that podman's argv hides, stop and write the finding — that
  is itself the answer (No Go or pitch rabbit hole).
- The session-state claim is backed by a transcript of the full
  round-trip: seeded worktree → in-sandbox commit → `shotgun deliver` →
  branch present on the main checkout.
