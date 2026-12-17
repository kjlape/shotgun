---
status: pitched
pitched: 2026-12-17
started: ~
completed: ~
audited: ~
slices: ~
---

# A developer runs Shotgun on a repo that has no Shotgun config of its own

## Brief

**Job:** When a developer uses Shotgun on a repo whose owners won't take Shotgun files (a client's, say), they want to keep that repo's sandbox settings on their own machine, so they can get the same sandbox on every clone and worktree without changing the repo or approving each new checkout.

**Steps:**
1. **Host-side project settings** (drafted below): a file the developer writes under `~/.config/shotgun/` sets a repo's profile, git mode, image, egress, agent, limits and masks for every checkout of it, with no approval.
2. **Recipes kept outside the repo** (shaped later): the host file names a Containerfile outside the repo, built and used without per-worktree approval. Closes `enhancements/containerfile-approval-per-worktree.md`.

---

## Unit 1: Host-side project settings

**Job:** When a developer launches Shotgun on any checkout of a repo that has no `.pi-sandbox`, they want the sandbox settings they keep on their own machine to apply, so they can sandbox a client repo (headless, on fresh worktrees included) without adding files to it or approving each checkout.

**Done when:** A developer writes the host settings file for a repo with no `.pi-sandbox` (`profile = "repo"`, `git = true`, `image = "<tag>"`), makes a fresh linked worktree, and runs `shotgun --headless <worktree> -- true`. The summary lists those three settings with the host file as their source, there is no approval prompt, and the exit code is 0. Deleting the file and repeating the launch shows the detected profile again.

### Fields

- **Size:** several days (bumped one size for security)
- **Budget:** 3 days
- **Budget source:** proposed
- **Sensitive:** security: a host file grants capabilities with no approval, so the sandbox must never be able to read or write it
- **Requested by:** repo owner, 2026-12-17, while trialing Shotgun on a client repo
- **Source:** Claude Code session, 2026-12-17
- **Depends on:** none

### Why it matters

| Claim | Observed / assumed | Source |
|---|---|---|
| Client repos can't hold Shotgun files, so a workflow repo copies a `.pi-sandbox` into every worktree before launch | observed | 2026-12-17 trial; the template lives in the owner's workflow repo |
| `.pi-sandbox` grants are approved per path, so every fresh worktree asks again (headless: exit 75) | observed | `lib/shotgun/approval.rb:198`, `enhancements/containerfile-approval-per-worktree.md` |
| Other developers would use Shotgun on such repos if setup needed no repo change | assumed | unknown; ask one teammate after unit 1 ships |
| Without it, every runner and developer keeps a copy step, and a repo that later gains its own `.pi-sandbox` silently changes behavior | assumed | — |

### What the code shows

- Repo settings come only from `<repo>/.pi-sandbox` (`lib/shotgun/override.rb:41-43`), read once per launch (`lib/shotgun/plan.rb:183`).
- Setting sources are already reported: the profile and git mode say whether they came from a flag, `.pi-sandbox` or detection (`lib/shotgun/plan.rb:189-196`).
- Approvals are keyed by the repo's realpath in `~/.config/shotgun/approvals.json` (`lib/shotgun/approval.rb:158`, `:198`).
- `~/.config/shotgun` is already off-limits to the sandbox (`lib/shotgun/paths.rb:75`).
- The `image` key is not approval-gated (`lib/shotgun/override.rb:14-15`); `containerfile` images are tagged per path (`lib/shotgun/images.rb:59`).
- `--profile` and `--git` already narrow without approval (`lib/shotgun/plan.rb:185-186`).

### Scope

**In:**
- One host file per repo, found by the repo's origin remote, so every clone and worktree of it shares the file. It accepts every `.pi-sandbox` key except `containerfile`, `paths` and `unmask`.
- Host-file settings need no approval, including ones that grant more.
- A malformed host file stops the launch with exit 2, naming the file.
- The pre-launch summary, dry run, session record and `launch` event show the host file as each setting's source.
- Command-line flags still win over the host file; `--allow-profiles` is still checked against the final profile.

**Out:**
- A repo's own `.pi-sandbox` behaves as today when no host file exists.
- The approval prompt and approval store don't change.
- The workflow runner keeps copying its template until it is changed separately.

**Cut to fit the budget:**
- `containerfile` in the host file → unit 2
- `paths` and `unmask` in the host file → unit 2 (they expose host paths and secrets and need their own review)
- A command that prints which config applies → dropped; the summary already shows it

### Risks

- Anything that puts the host file within the sandbox's reach lets an agent grant itself capabilities. Stop and come back if any setup, profile or mount would expose `~/.config/shotgun`.
- Remote URLs come in several forms (ssh, https, local path), and some repos have none. Stop and come back if matching needs more than the origin remote plus the common-git-dir fallback.

### Decisions

- Decided: the file lives at `~/.config/shotgun/projects/<host>/<owner>/<name>.toml`, matched by the origin remote; a repo with no origin falls back to its common git dir's path. Not chosen: matching by checkout path, because every fresh worktree would need its own file.
- Decided: when a host file exists, it replaces the repo's `.pi-sandbox` entirely, and the summary says the repo file was ignored. Not chosen: merging per key, which raises precedence questions per key; it can come later behind its own key.
- Decided: use `~/.config/shotgun`, not `$XDG_CONFIG_HOME`, for now. Not chosen: honoring `$XDG_CONFIG_HOME`, because the sandbox protection is on the fixed path, and a missed protection there would let the sandbox rewrite its own grants.
- Decided: a host file needs no approval. Not chosen: approval-gating it, because only the developer can write it, like command-line flags.
- Decided: `containerfile`, `paths` and `unmask` wait for unit 2. Not chosen: all keys now, because those three widen what the sandbox sees.
- Decided: a bad host file stops the launch. Not chosen: skipping it with a warning, because a headless launch would quietly fall back to looser defaults.

### Spec

- Origin remote in ssh or https form for the same repo matches the same file.
- A repo with no origin matches by its common git dir's path, so linked worktrees of one checkout share a file.
- With both files present, the summary says the repo's `.pi-sandbox` was ignored.
- An unknown key in the host file refuses the launch, naming the key and the file path.
- `containerfile`, `paths` or `unmask` in the host file is refused, naming the key and saying it is not supported there yet.
- `git = true` from the host file on a profile other than `repo` is refused with the same exit 2 and reason as from `.pi-sandbox`.

### Research step

- **Question:** which remote URL forms occur in practice (ssh, https, local path, several remotes), and does any leave a repo unmatched?
- **Time box:** 1 hour
- **Answer looks like:** a short table of URL forms to file paths, added to this pitch

### Rollback

- Deleting the host file returns that repo to its `.pi-sandbox` or detection. Reverting Shotgun needs no migration: the feature only adds a file read at launch.

---

Shaped from: claude-code session 242c0bc5, host project config, 2026-12-17
