---
status: completed
completed: 2026-09-27
audited: ~
wave: 2
---

# Slice 02 — Per-session workspace volume over a read-only `/host`

**Depends on:** 01-git-capability-grant
**Parallel with:** none (03 and 04 both depend on this slice)

**Done when:** With `git = true` approved, `shotgun <repo>`:
- binds the host checkout **read-only** at `/host` (plus a linked worktree's common git dir, read-only, at its translated path) and never binds it at `/workspace`;
- mounts a fresh named volume `<state volume>-<id>` at `/workspace`, and runs the agent in a clone of `/host` there, checked out on `shotgun/<id>` at the host's launch-time `HEAD`, with `user.name`/`user.email` set to the identity the host's commits in this repo would get, or to a fixed fallback when the host has none;
- labels the container `shotgun.session=<id>`;
- writes a host-side record `~/.config/shotgun/sessions/<state volume>/<id>.json` holding `id`, `repo`, `volume`, `branch`, `base` and `delivered: false` before podman starts;
- prints `read-only: <repo> → /host` and `private clone: session <id> → /workspace (branch shotgun/<id>)` in place of the `mounting: <repo> → /workspace` and `read-only: git hooks and config` lines.

Without the key, the argv and summary are byte-for-byte unchanged. `bundle exec rake` passes including the new tests, and `SHOTGUN_INTEGRATION=1` proves that inside the sandbox `touch /host/x` and `git -C /host commit` fail, while `git commit` in `/workspace` succeeds and the commit is on `shotgun/<id>` in the session volume.

---

## Deliverables

### Session identity and records — `lib/shotgun/session.rb` (new)

Pure functions plus a thin store. Records live on the host, under `~/.config/shotgun/` (a `Paths::PROTECTED_DIRS` entry), so the agent can't edit `base` or `delivered` or point a record at another volume.

```ruby
class Shotgun::Session
  DIR = File.join(".config", "shotgun", "sessions") # under $HOME; see Paths::PROTECTED_DIRS
  LABEL = "shotgun.session"

  # Unique to the second plus 16 random bits, so parallel launches in the
  # same second still get different branches: "20260927-084215-k3f9".
  # @param time [Time]  @param suffix [String] 4 hex chars (SecureRandom.hex(2))
  # @return [String]
  def self.id(time = Time.now, suffix = SecureRandom.hex(2))

  # @return [String] "shotgun/<id>"
  def self.branch(id)

  # One volume per session, named after the repo's state volume:
  # "shotgun-clientrails-a1b2c3-20260927-084215-k3f9"
  # @param repo_dir [String]  @return [String]
  def self.volume(repo_dir, id)

  # @param repo_dir [String]  @param home [String] (default Paths.home)
  # @return [String] ~/.config/shotgun/sessions/<Slug.state_volume(repo_dir)>
  def self.dir(repo_dir, home: Shotgun::Paths.home)

  # @param base [String] full SHA of the host HEAD at launch
  # @return [Hash] {"id", "repo", "volume", "branch", "base", "started" (iso8601), "delivered" => false}
  def self.new_record(repo_dir, id:, base:, started: Time.now)

  # Atomic write (tmp + rename, 0600; dir 0700), like Approval.save.
  def self.write(dir, record)

  # @return [Array<Hash>] every parseable record in dir, newest "started" first;
  #   malformed files and records missing a key are skipped; [] when dir is absent
  def self.all(dir)

  # Sessions ready for delivery: not delivered and not running. Pure; the
  # running ids come from running_ids. Shared by deliver (03) and the launch
  # notice (04), which is why it lands here.
  # @param records [Array<Hash>]  @param running [Array<String>] session ids
  # @return [Array<Hash>]
  def self.pending(records, running:)

  # Ids of containers still carrying the session label:
  #   podman ps --filter label=shotgun.session --format '{{index .Labels "shotgun.session"}}'
  # A session whose launcher was killed still counts as running while its
  # container lives, and as ended once it's gone, so no "ended_at" write is
  # needed from the launcher.
  # @return [Array<String>]
  # @raise [Shotgun::Error] "podman is not installed" (same as Runner)
  def self.running_ids
end
```

### Launch-time base — `lib/shotgun/git_dir.rb`

```ruby
# The commit the host checkout has at launch; the clone starts here and
# deliver counts the agent's commits from it. `git rev-parse` runs no hooks
# or fsmonitor.
# @param repo_dir [String]  @return [String] 40-hex SHA
# @raise [Shotgun::Error] "git = true needs a git repo with at least one commit"
def self.head(repo_dir)

# The identity the user's own commits in this repo would get:
#   git -C <repo_dir> config --get user.name / user.email
# This resolves system, global, includeIf and repo-local config, so a
# per-repo email is honored. It reads values only and, like `rev-parse`,
# runs no hooks or fsmonitor.
# @param repo_dir [String]
# @return [Hash] {name: String|nil, email: String|nil}, nil when unset or empty
def self.identity(repo_dir)
```

`GitDir.mount` gains `root: WORKSPACE` so the worktree common dir can be translated under `/host` instead; `common_dir` takes the same root. The validation (`objects/`, `home_exposure`, `protected_hit`) is unchanged. That is the `paths.rb`-backed check this slice relies on for the only new host path it binds.

### Pre-agent clone — `lib/shotgun/session.rb`

```ruby
# Wraps the agent command so the clone exists before the agent starts:
#   sh -c 'set -e
#          git clone --quiet --no-checkout --no-hardlinks /host /workspace
#          cd /workspace
#          git switch --quiet -c <branch> <base>
#          git config user.name <name>; git config user.email <email>
#          exec "$@"' shotgun-setup <command…>
# The values are Shellwords-escaped into the script. name/email come from
# GitDir.identity, read on the host (values only, never a mount). A nil
# value falls back to FALLBACK_NAME/FALLBACK_EMAIL, so the clone always has
# an identity and the agent's first commit can't fail with "unable to
# auto-detect email address". The fallback is only a default so commits
# work. It isn't an authorship marker (see the pitch's No Gos).
# Empty command → [Harness::AGENT].
# @return [Array<String>]
FALLBACK_NAME = "shotgun"
FALLBACK_EMAIL = "shotgun@localhost.invalid"
def self.setup_command(id:, base:, name:, email:, command:)
```

The session volume is new on every launch, so the clone never meets an existing one. `origin` in the clone points at `/host`, so the agent can `git fetch origin` to see newer host commits, read-only.

### Workspace-volume launch — `lib/shotgun/launch.rb`

`RepoLaunch` gains `workspace_volume:` and `labels:` (both default nil). When `workspace_volume` is set, `podman_args` emits

```
-v <repo>:/host:ro,z  -v <workspace_volume>:/workspace  --label shotgun.session=<id>
```

in place of `-v <repo>:/workspace:Z`. The shared `z` label keeps parallel sessions on one repo working on SELinux hosts (see `bugs/selinux-private-label-breaks-parallel-sessions.md`); `ro` is the point of this mode. Everything else in the argv is unchanged.

### Plan integration — `lib/shotgun/plan.rb`

`Plan` gains `session:` (the record to write, nil without git). When `override.git`:
- `id = Session.id`, `base = GitDir.head(abs)`, `identity = GitDir.identity(abs)`, `record = Session.new_record(...)`;
- extra mounts: `GitDir.mount(abs, root: "/host")` with `"ro"`, **no** `GitDir.guards` (nothing they protect is writable), plus the existing path mounts and harness forwarding;
- `command: Session.setup_command(...)`, `workspace_volume: Session.volume(abs, id)`, `labels: {Session::LABEL => id}`;
- summary swaps in the two lines from "Done when".

### CLI — `exe/shotgun`

`launch_plan` writes `plan.session` with `Session.write(Session.dir(repo), record)` after approval and before `Runner.run`. It writes under `SHOTGUN_NO_LAUNCH` too, so the CLI tests can see the record.

### Docs — `docs/profiles.md`, `docs/ARCHITECTURE.md`

Add a "`repo` with `git = true`" subsection to `profiles.md`: the checkout is read-only at `/host`, the agent works in a per-session clone at `/workspace`, its uncommitted work stays in the session volume, and work reaches the host only through `shotgun deliver`. Add `session.rb` to the ARCHITECTURE file table.

### Image — `container/Containerfile`

A new named volume copies the ownership of the image's `/workspace`. If the integration test shows it root-owned, `chown dev:dev /workspace` in the image.

---

## Tests

- `Shotgun::SessionTest#test_id_format_and_uniqueness` — matches `/\A\d{8}-\d{6}-\h{4}\z/`; same `time` with different suffixes gives different ids
- `Shotgun::SessionTest#test_record_round_trip` — `write` then `all` returns the record; malformed JSON and a record missing `base` are skipped; ordered newest first; absent dir → `[]`
- `Shotgun::SessionTest#test_pending` — excludes `delivered: true` records and ids in `running:`
- `Shotgun::SessionTest#test_setup_command` — script contains the clone, `switch -c shotgun/<id> <base>`, both identity configs (a nil name or email falls back to `FALLBACK_NAME`/`FALLBACK_EMAIL`, never omitted), escapes a name with a quote, ends in `exec "$@"`, and the command follows `shotgun-setup`; empty command → `pi`
- `Shotgun::GitDirTest#test_head` — returns the SHA of a fixture repo's HEAD; raises on an empty repo and on a non-git dir
- `Shotgun::GitDirTest#test_identity` — a fixture with only repo-local `user.name`/`user.email` returns them; with `GIT_CONFIG_GLOBAL`/`GIT_CONFIG_SYSTEM` pointed at `/dev/null` and no local values, it returns both nil
- `Shotgun::GitDirTest#test_mount_under_host_root` — a worktree's common dir translates under `/host`, same validation errors as before
- `Shotgun::LaunchTest#test_workspace_volume_args` — `/host:ro,z`, the volume at `/workspace`, and the label; no `:/workspace:Z` bind; unchanged argv when `workspace_volume` is nil
- `Shotgun::PlanTest#test_git_mode_mounts_and_summary` — no `GitDir.guards` binds, the two summary lines present, the `mounting: … → /workspace` line absent; without `git` the plan equals today's
- CLI (`SHOTGUN_NO_LAUNCH=1`, `HOME` in a tmpdir): `shotgun --yolo <git fixture>` prints the summary lines, the "would run" argv carries `/host:ro,z` and the label, and `~/.config/shotgun/sessions/<slug>/<id>.json` exists with `delivered: false` and `base` equal to the fixture's HEAD. A fixture with only a repo-local `user.email` has that email in the "would run" setup script, and one with no identity at all (`GIT_CONFIG_GLOBAL=/dev/null`) has the fallback
- Integration (`SHOTGUN_INTEGRATION=1`): `shotgun --yolo <repo> sh -c '…'` where the script asserts `touch /host/x` fails, `git -C /host commit --allow-empty -m x` fails, and `git commit --allow-empty -m agent` in `/workspace` succeeds; then on the host, `podman volume inspect` the session volume and `git -C <mountpoint> log -1 --format=%s shotgun/<id>` prints `agent`; the host repo's refs are unchanged
