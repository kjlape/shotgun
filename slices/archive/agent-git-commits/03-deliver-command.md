---
status: completed
completed: 2026-09-27
audited: ~
wave: 3
---

# Slice 03 — `shotgun deliver` lands branches on the host

**Depends on:** 02-session-workspace
**Parallel with:** 04-launch-pending-notice

**Done when:** In a repo with one ended, undelivered session whose clone has commits on top of `base`, `shotgun deliver [<repo>]` (default `.`) exits 0, creates `shotgun/<id>` in the host repo at the clone's `HEAD`, prints

```
→ delivering agent work from 1 completed session:
    shotgun/<id>  N commits  "<tip subject>"
  delivered 1 branch to <repo>
```

marks the record `delivered: true`, and a second `shotgun deliver` prints `nothing to deliver`. Also:
- a session whose container is still running is skipped and left pending;
- a session with no commits beyond `base` (or whose volume no longer exists) prints nothing and is marked delivered;
- an existing `shotgun/<id>` branch is never moved;
- a failure before any branch is created delivers nothing, and a failure after some branches were created lists those first;
- the user's checked-out branch never moves;
- a poisoned clone's config and hooks never run.

`bundle exec rake` passes with the new tests, and `SHOTGUN_INTEGRATION=1` proves a real delivery end to end.

---

## Deliverables

### Delivery (functional core + thin git shell) — `lib/shotgun/deliver.rb` (new)

```ruby
class Shotgun::Deliver
  TMP = "refs/shotgun-deliver"   # temporary refs, removed before exit

  # sha: the fetched clone HEAD; commits: base..sha count; subject: tip subject
  Item = Struct.new(:record, :clone, :tmp_ref, :sha, :commits, :subject, keyword_init: true)

  # The clone is agent-written. Host git reads it only as a fetch source, and
  # only if its git dir can't redirect host git elsewhere on the host.
  # @param clone [String] host path (volume Mountpoint)
  # @raise [Shotgun::Error] when <clone>/.git is missing, a symlink, or a
  #   file, or when .git/commondir or .git/objects/info/alternates exists
  def self.check_clone(clone)

  # Phase 1, touches no branch. For each pending record, in order:
  #   mountpoint via `podman volume inspect --format {{.Mountpoint}}`; missing volume → empty
  #   check_clone
  #   git -C repo -c transfer.fsckObjects=true fetch --no-tags --no-write-fetch-head \
  #       <clone> +HEAD:<TMP>/<id>-<pid>
  #   commits = git rev-list --count <base>..<tmp>   (host objects only now)
  #   subject = git log -1 --format=%s <tmp>
  #   refuse if refs/heads/shotgun/<id> exists and points elsewhere
  # Any error removes every temp ref made so far and re-raises: nothing delivered.
  # @return [Array(Array<Item>, Array<Hash>)] [deliverable items, empty records]
  def self.prepare(repo_dir, records)

  # Phase 2. Per item: `git update-ref refs/heads/shotgun/<id> <sha> ""`,
  # where the empty old value means the ref must not exist, so creation is
  # atomic and never fast-forwards. A branch that already points at <sha> (a
  # concurrent deliver won) counts as delivered. Then delete the temp ref.
  # @yield [Item] after each branch is created, so the caller can mark and print it
  # @raise [Shotgun::Error] on the first failure, after removing remaining temp refs
  def self.create_branches(repo_dir, items)
end
```

`git fetch <path>` from a local path runs `upload-pack` against the clone, which does not honor repo-level `uploadpack.packObjectsHook` and runs no hooks or `core.fsmonitor`. `check_clone` closes the redirects (`commondir`, `alternates`, a `.git` file or symlink) that could make host git read some other repo on the host. Fetching into a temporary ref first means every later step reads only objects already in the host repo.

### CLI command — `exe/shotgun`

`shotgun deliver [<repo>]`:
1. `Paths.validate_repo`; `records = Session.all(Session.dir(repo))`; `pending = Session.pending(records, running: Session.running_ids)`.
2. None → `nothing to deliver`, exit 0.
3. `Deliver.prepare`. On error: `shotgun: <message>`, exit 2, nothing delivered. Empty records are marked `delivered: true` silently.
4. No items → `nothing to deliver`, exit 0. Otherwise print the header and one line per item (`1 commit` / `N commits`), then `create_branches`, marking each record delivered in the block.
5. On a phase-2 error, print `  delivered N branch(es) to <repo>` for those already created, then `shotgun: <message>`, exit 2. On success print `  delivered N branch(es) to <repo>`, exit 0.

`deliver` never prompts and ignores `--yolo`. Add it to `usage_error`'s usage line and to `docs/WORKFLOW.md` "Running".

---

## Tests

Tests build real git repos in tmpdirs. The "session volume" is a plain directory, reached by stubbing `Deliver`'s mountpoint lookup; `Session.running_ids` is stubbed too.

- `Shotgun::DeliverTest#test_check_clone_rejects_redirects` — `.git` symlink, `.git` file, `commondir`, `objects/info/alternates` each raise; a plain clone passes
- `Shotgun::DeliverTest#test_prepare_counts_from_base` — a clone with 2 commits on top of `base` gives `commits: 2` and the tip subject; a clone at `base` is returned as empty; an agent that switched back to `master` and committed there is still delivered (HEAD is what counts)
- `Shotgun::DeliverTest#test_prepare_failure_leaves_no_trace` — second record's clone fails `check_clone` → raises, no `refs/shotgun-deliver/*` and no `shotgun/*` branch remain
- `Shotgun::DeliverTest#test_create_branch_is_atomic` — a pre-existing `shotgun/<id>` at another SHA is refused and untouched (not fast-forwarded, even when it's an ancestor); one already at `<sha>` counts as delivered
- `Shotgun::DeliverTest#test_fetch_runs_no_source_config` — the clone's config sets `core.fsmonitor`, `uploadpack.packObjectsHook` and `core.hooksPath`, and has `hooks/*` scripts, all writing a canary file; after `prepare` + `create_branches` the canary doesn't exist
- `Shotgun::DeliverTest#test_checked_out_branch_unmoved` — host `HEAD` and its branch SHA are identical before and after
- CLI (`HOME` in a tmpdir, podman stubbed through a `PATH` shim that answers `volume inspect` and `ps`): one pending session → exact three-line output, exit 0, record marked; rerun → `nothing to deliver`; a running session → `nothing to deliver`, record still pending; two sessions where the second's branch is planted between phases → first branch line and `delivered 1 branch` printed, then the error, exit 2
- Integration (`SHOTGUN_INTEGRATION=1`): slice 02's sandbox commit → `shotgun deliver <repo>` → the host has `shotgun/<id>` with the commit, the user's branch is unmoved, and a rerun prints `nothing to deliver`

---

## Implementation notes

- **Reading a rootless volume.** `volumes/<name>/` is a 0700 dir owned by a subordinate uid, so the host user can't stat the clone. Only the reading side enters podman's user namespace: `check_clone(clone, wrap:)` runs its probe under `podman unshare`, and the fetch passes `--upload-pack 'podman unshare git upload-pack --strict'`. The fetching git stays the plain host user, so objects and refs written into the host repo keep the user's ownership (the integration test checks every file under `.git`). `prepare` takes `mountpoint:` and `wrap:` (`[]` in unit tests).
- **`--strict` and `<clone>/.git`.** The fetch source is the vetted git dir itself, and `--strict` stops upload-pack from trying `<path>/.git` or `<path>.git` instead.
- **Tighter redirect check.** Beyond `commondir`/`alternates`/`.git` file or symlink, `check_clone` refuses any symlink under `.git`: a symlinked `objects/`, `refs/` or `packed-refs` would otherwise let the fetch copy another host repo in, where the next session could read it at `/host`.
- **Also closed:** `--no-recurse-submodules` (host submodule config must not fetch remotes, a No Go); agent-written tip subjects have control characters replaced before printing.
- **Output order.** Item lines print as each branch lands (in `create_branches`' block), so a phase-2 failure lists exactly what was delivered.
- **Without undelivered records** `deliver` doesn't call `podman ps`, so it works (prints `nothing to deliver`) where podman isn't installed.
