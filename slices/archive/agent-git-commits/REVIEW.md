# Review: agent-git-commits pitch and slices

Reviewed: 2026-09-27
Scope: `pitches/archive/agent-git-commits.md` and `slices/archive/agent-git-commits/00`–`04`, checked against the code as of `1aec14c`.

12 findings. The first three break the plan's core premise or storage model, so fix them before building any slice.

## High

### 1. The host `.git` is not read-only in the sandbox

- **Where:** `pitches/archive/agent-git-commits.md:14`, `00-overview.md:13`
- **Problem:** The pitch says the host `.git` is pinned read-only, so the agent can't commit. In a normal repo, `GitDir.guards` (`lib/shotgun/git_dir.rb:58-61`) mounts `/workspace/.git` read-write. Only `hooks/` and `config` are read-only. `docs/profiles.md:18` says so: "Git inside the sandbox can still commit". The overview keeps these guards "exactly as they are", so the No Go at pitch:105 ("does not let the sandbox write any part of the host repo's git data") is already broken.
- **Impact:** An agent can commit or plant refs straight into the host `.git` without going through `deliver`. The read-only `/var/shotgun/git` serve mount in slice 01 exposes a directory the agent can already write through `/workspace/.git`.
- **Fix:** Add a slice that makes `/workspace/.git` read-only when `git = true` (with a matching check in `lib/shotgun/paths.rb`), or rewrite the pitch's premise and No Go to match reality.

### 2. The clone path is outside the state volume

- **Where:** `02-private-clone-sessions.md:32`
- **Problem:** `CLONE = "/home/dev/.shotgun/clone"`, but the state volume is mounted at `/home/dev/.pi` (`lib/shotgun/launch.rb:32`) and the container runs with `--rm`.
- **Impact:** The clone lives in the container's throwaway filesystem. Every agent commit is lost when the session exits, `deliver` has nothing to fetch, and the slice's integration test can't pass.
- **Fix:** Put the clone under the mounted volume path, or mount a dedicated volume at the clone path.

### 3. Sessions share one clone and one record

- **Where:** `02-private-clone-sessions.md:25-45`
- **Problem:** `Slug.state_volume` gives one volume per repo, not one per session. `CLONE` is a single fixed path and `RECORD = "session.json"` is one file at the volume root.
- **Impact:**
  - A second launch finds the clone already there, so `git clone` fails, or setup has to wipe the earlier clone.
  - Each launch overwrites `session.json`, so earlier undelivered sessions are lost.
  - Parallel sandboxes share one clone and one record.
  - `pending(volume_root)` "across sessions" has no storage layout that supports more than one session. This contradicts the pitch's "each session commits into its own private clone" (pitch:69).
- **Fix:** Use a per-session layout, e.g. `<volume>/sessions/<id>/clone` and `<volume>/sessions/<id>/session.json`, and have `pending` scan `sessions/`.

## Medium

### 4. Session ids are only unique to the minute

- **Where:** `02-private-clone-sessions.md:28-29`
- **Problem:** The id format is `YYYY-MM-DD-HHMM`.
- **Impact:** Two parallel launches in the same minute get the same `shotgun/<id>` branch. Slice 03 then raises a collision error and `deliver` exits 2.
- **Fix:** Add seconds and a short random suffix.

### 5. Records have no "completed" state and no base commit

- **Where:** `02-private-clone-sessions.md:34-36`
- **Problem:** The record is written as `delivered: false` at launch and nothing marks the session as finished. It also doesn't store the commit the clone started from.
- **Impact:**
  - `deliver` and the launch notice count sessions that are still running as completed.
  - `deliver` fetches a running session's partial work and marks it delivered, so later commits are never delivered.
  - Slice 03's "count commits on `shotgun/<id>`, skip empty" can't tell agent commits from inherited history. A session with no commits of its own would be delivered as a branch carrying the whole history.
- **Fix:** Record `base` (the SHA the clone started from) at launch, set `ended_at` when the session exits, and have `deliver` consider only ended sessions and count `base..shotgun/<id>`.

### 6. Nothing puts agent commits on `shotgun/<id>`

- **Where:** `02-private-clone-sessions.md:51-61`
- **Problem:** Setup clones the repo, which checks out the host's HEAD branch, but never creates or checks out `shotgun/<id>`, and the agent is never told to use it. Slice 03 reads only `shotgun/<id>` from the clone.
- **Impact:** An agent that commits on the branch it was given (e.g. `master`) has all its work treated as empty and silently dropped.
- **Fix:** Run `git switch -c shotgun/<id>` during setup, or have `deliver` take whatever HEAD the clone ended on (`base..HEAD`).

### 7. The trailer mechanism doesn't exist in git

- **Where:** `02-private-clone-sessions.md:58-60`
- **Problem:** `commit.trailerCmd` isn't a git setting. `trailer.<token>.cmd` only applies through `git interpret-trailers` or an explicit `git commit --trailer`. A commit template is ignored by `git commit -m`.
- **Impact:** Normal agent commits carry no `Shotgun-Session` marker. Delivery "rewrites nothing" (slice 03:119-120), so the pitch's "Honest authorship" promise isn't kept. Any marker set in the clone's config can also be changed by the agent.
- **Fix:** Enforce authorship on the host at delivery: verify the marker, or recognize agent commits by `base..tip`. Alternatively use a `commit-msg` hook, but note the agent can remove it.

### 8. Adding `git` to approval records expires existing approvals

- **Where:** `01-git-capability-grant.md:76`
- **Problem:** `to_record` gains `"git" => git` for every record. Approvals already saved as `{"profile","paths"}` stop matching in `approved?` (`lib/shotgun/approval.rb:201`), even for repos that never set `git`.
- **Impact:** After upgrading, every user with pins or `~/` paths is prompted again, and non-TTY launches fail with "not launching: this request is not approved".
- **Fix:** Only add the key when `git` is true, or treat a missing key as `false` when comparing.

### 9. `git = true` isn't limited to the `repo` profile

- **Where:** `01-git-capability-grant.md:100`
- **Problem:** The Plan wiring appends the serve mount (and slice 02 adds the clone) regardless of profile. That contradicts the pitch's "no other profiles" and the overview's claim that compose and gui are untouched. No slice rejects the combination.
- **Impact:** `profile = "compose"` with `git = true` sets up untested git plumbing in compose, gui and gui-compose sandboxes.
- **Fix:** Reject `git = true` on any profile other than `repo` when the config is loaded, and add a test for it.

### 10. `deliver` doesn't refuse to overwrite an existing branch atomically

- **Where:** `03-deliver-command.md:113-125`
- **Problem:** A plain `git fetch <clone> shotgun/<id>:refs/heads/shotgun/<id>` (without `+`) still fast-forwards an existing branch. Refusing to overwrite therefore needs a separate check, which can race with a concurrent `deliver`.
- **Impact:** An existing `refs/heads/shotgun/<id>` is fast-forwarded instead of refused. Because of #1, the agent can also plant that ref in advance through the writable `/workspace/.git`, which either forces a collision or seeds a branch the user will take for delivered work.
- **Fix:** Fetch into a temporary ref, then create the branch with `git update-ref refs/heads/shotgun/<id> <sha> ""` (the empty old value means it must not exist yet), and delete the temporary ref.

## Low

### 11. A partial delivery isn't reported

- **Where:** `03-deliver-command.md:131`
- **Problem:** `deliver` fetches and marks sessions one at a time, but exits 2 on the first error "without partial summary claims".
- **Impact:** With 2 sessions where the second collides, the first branch is created and marked delivered, but the user sees only the error.
- **Fix:** Print what was delivered before the error, or check every session before fetching any.

### 12. The CLI test targets a command with no approval logic

- **Where:** `01-git-capability-grant.md:109`
- **Problem:** The test expects `shotgun detect <repo>` to print the approval request line, but `detect` (`exe/shotgun:69-94`) never builds or prints an `Approval::Request`.
- **Impact:** The test fails as written unless the slice also changes `detect`, and the Deliverables don't list that change.
- **Fix:** Either test the launch path's approval prompt instead, or add a `detect` change to the slice's Deliverables.

## Suggested next steps

1. Decide #1: lock down `/workspace/.git` as part of this cycle, or narrow the pitch's promise. This changes the pitch's Solution section and No Gos.
2. Redesign slice 02's storage (#2–#6): per-session directories on the mounted volume, collision-proof ids, `base` and `ended_at` in the record, and an explicit session branch.
3. Replace the trailer mechanism (#7) with a check done on the host at delivery.
4. Fold #8–#12 into slices 01 and 03 as small edits.

## Resolution (2026-09-27)

| # | Resolution |
|---|---|
| 1 | Git mode binds the host checkout read-only at `/host`, and a linked worktree's common dir read-only too. The agent works in a per-session volume at `/workspace`. The pitch's Problem now describes today's writable `.git` accurately. The default mode is left alone and named as a Rabbit Hole. The `/var/shotgun/git` serve mount is gone (01, 02). |
| 2 | The clone lives in its own named volume mounted at `/workspace`, not in the container's throwaway filesystem (02). |
| 3 | One volume per session (`<state volume>-<id>`) and one host-side record per session under `~/.config/shotgun/sessions/<slug>/<id>.json`, out of the agent's reach (02). |
| 4 | Ids are `YYYYMMDD-HHMMSS-<4 hex>` (02). |
| 5 | The record stores `base`. "Ended" means no running container carries the `shotgun.session=<id>` label, so the launcher never has to write `ended_at`. Deliver counts `base..HEAD` (02, 03). |
| 6 | Setup runs `git switch -c shotgun/<id> <base>`. Deliver takes the clone's `HEAD`, whatever branch the agent ended on (02, 03). |
| 7 | Dropped. Marking or verifying authorship is out of scope (a pitch Rabbit Hole and No Go). The clone only gets the host's effective `user.name`/`user.email` for this repo (or a fixed fallback when unset) so commits work (02). |
| 8 | `"git" => true` goes into the record only when set, and a test covers a legacy record (01). |
| 9 | `Override.resolve` raises for `git = true` on any profile but `repo` (01). |
| 10 | Deliver fetches into a temporary ref, then creates the branch with `update-ref <ref> <sha> ""` (03). |
| 11 | Two phases. Everything is fetched and checked before any branch is created. A phase-2 failure lists what was already delivered (03). |
| 12 | The CLI test goes through the launch path. `detect` is only tested for the profile rejection, which it already reaches through `Override.resolve` (01). |
