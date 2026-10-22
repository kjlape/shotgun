# The delivery dirty check can miss a same-size edit made just after the index was written

**Severity:** serious · **Where:** `lib/shotgun/workspace_status.rb` (`SCRIPT`, `copy "$g/index" "$d/index"`)
**Estimated effort:** penny
**Estimated value:** dollar

`WorkspaceStatus.dirty?` copies the clone's index into a temp git dir with `cat`, so the copy's mtime is "now", not the original's. Git's racy-clean protection re-reads a file's content only when its recorded mtime isn't older than the index file's mtime. With the fresh copy, every entry looks safely older, so git trusts the stat data. A file rewritten at the same size, within the same kernel timestamp tick as the clone's index write, then has identical stat data and reads as clean. Git run on the clone itself does see the change.

**Repro:** a standalone loop shaped like `test_split_index`: `git clone`, an immediate same-size rewrite (`one\ntwo\n` → `changed\n`), then `git status --porcelain` against the clone's own index and against a `cat` copy. On tmpfs with git 2.55.0, 2026-10-14:
- 500 trials: the real index saw the edit 500/500; the `cat` copy missed it 2/500.
- 1500 trials: the `cat` copy missed it once. A copy with the original mtime restored (`touch -r`) saw it 1500/1500.

This is the cause of the `test_split_index` flake in [flaky-session-and-workspace-status-tests](flaky-session-and-workspace-status-tests.md): that test writes `changed\n` over the 8-byte `one\ntwo\n` straight after cloning.

**Impact:** `Deliver` (`deliver.rb:176`) treats the session as clean and delivers it. The record is then marked delivered, `shotgun clean` lists the volume as removable, and a yes deletes it, uncommitted edit included. That turns a rare miss into lost work. The window is narrow: the edit must keep the file's size and land in the same timestamp tick (a few ms) as the last index write, with nothing refreshing the index afterwards. A tool that writes files right after a `git commit`/`git add` at the end of a session can hit it.

**Fix direction:** keep the original index's mtime on the copy, e.g. `touch -r "$g/index" "$d/index"` after the `cat`, and the same for `sharedindex.*`. That way git's racy check compares against the real index write time. The copy stays plain data, so the trust model is unchanged. Turn the repro into a deterministic unit test by forcing the race: set the file's mtime equal to the index's (`touch -r`) after a same-size rewrite, then assert `dirty?`.

## Open Questions

- Whether restoring the mtime fully covers the split-index case, where racy detection also involves the shared index file's timestamp. Needs a test with `--split-index`.
- Whether filesystems with coarser timestamps (1 s on some, or overlay inside a podman volume) widen the window in real sessions. Only tmpfs was measured.

## Decision

Fixed in `473def6`: the `copy` helper in `WorkspaceStatus::SCRIPT` now runs `touch -r` so every copied git file keeps its original mtime, and fails the script if the touch fails. `test_split_index` went from 1/150 failures to 0/600. No deterministic regression test exists: the race needs a rewrite in the same kernel tick as the index write, which a test can't force, so `test_split_index` only catches a regression by chance. Behaviour on 1-second-timestamp filesystems is unmeasured; the mtime copy is exact there too.
