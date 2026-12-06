# A repo's containerfile approval doesn't follow it into a new worktree

**Priority:** P2, blocks unattended launches of repos that build their own image · **Where:** `lib/shotgun/approval.rb` (the store is keyed by the repo's realpath), `lib/shotgun/images.rb` (`repo_image`: the tag is per path), `exe/shotgun` (`resolve_image`: a build on every launch)

**Scenario:** a supervisor launches `--headless` on a fresh linked worktree per run, and the repo's `.pi-sandbox` has `containerfile = "sandbox/Containerfile"` (the app image recipe of roadmap D6). The build grant is approved per realpath, and every worktree is a new path, so every headless run exits 75 (`request_not_approved`) before anything is built. `--git` and `--profile` (2026-12-05) cover git mode and a narrowing profile pin, but a containerfile is a real grant: its bytes are written by the agent-editable workspace, so no narrowing flag can stand in for it.

What happens once a worktree is approved (found while building `--git`/`--profile`):

- **Tag per path.** `Images.repo_image` derives the tag from the path's slug (`localhost/shotgun-<name>-<sha6>:repo`), so each worktree gets its own tag.
- **No full rebuild per worktree.** `podman build` runs on every launch (no caching policy, by design: the launch runs the verified image ID of this build), but podman's layer cache is keyed by instruction and content, not by path or tag. A worktree whose recipe and copied files match another's reuses every layer; the new tag points at the same image ID, so disk use doesn't grow. What each launch does pay is the build-context transfer (the whole worktree minus `.containerignore`) and the sealed verification probe.
- **Tags accumulate while worktrees exist.** One tag per worktree path. `shotgun clean --everywhere` keeps the tag of every known repo (session records, approval store) that still builds from a containerfile, and untags those whose worktree is gone, so a supervisor that removes finished worktrees keeps this bounded. The approval records of removed worktrees stay in the store.

**Proposal** (pick one; neither is small):

- **Host-built image flag.** The supervisor builds and approves once, host-side (`shotgun build-image <repo>` or `podman build` plus `shotgun verify-image`), then launches each worktree with `--image <id>`: the host's choice, like `--agent`, verified against the image contract, overriding the worktree's `containerfile` key (which then asks for nothing). The worktree's own recipe edits never build unattended.
- **Approval by content, not path.** Let an approval for a containerfile digest made in one checkout cover the same bytes in another checkout of the same repository (same common git dir). Narrower than a global digest allowlist, but it ties approvals to git topology, which the agent can influence in a non-git-mode workspace.

**Open questions:** whether the first option should also cover the `image` key (named images are not verified today); whether `clean` should prune approval records of paths that no longer exist; whether the build context can be made smaller than the worktree by default.
