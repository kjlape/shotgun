# Shotgun capability profiles

Shotgun runs the agent process tree inside a rootless Podman container whose
only writable host path is the repo, plus a per-project named volume for agent
state. The profile decides what extra reach, if any, the sandbox gets.

## `repo`

The default. Repo mounted read/write at `/workspace`; agent state in a named
volume. Nothing else from `$HOME` is writable, no host container socket. TUI
apps need nothing special beyond a real PTY. Standard container-to-host
networking reaches host-published ports — use this when a stack already runs
on the host.

The git dir's `hooks/` and `config` (and `config.worktree` files, when
`extensions.worktreeConfig` is on) are mounted read-only, as is a linked
worktree's `.git` file, so the agent can't plant code for host git to run.
Git inside the sandbox can still commit, but commands that write config
(`git remote add`, `git push -u`) fail there; run them on the host.

**Guarantee:** the agent cannot write outside the repo (or read `$HOME` beyond
the vetted list below) and cannot exec against a host container engine.

### `repo` with `git = true`

A repo can ask for git mode in `.pi-sandbox` (`git = true`). Like a profile
pin, it needs your one-time approval before launch, and it is refused on any
profile but `repo`. In git mode the sandbox is laid out differently:

- **`/host` is your checkout, read-only.** The working tree and its git data
  (and a linked worktree's common git dir) are all read-only, so the agent
  can read history, branches and your uncommitted files but can't write,
  delete or plant anything there. Nothing is pinned piecemeal: none of the
  host repo is writable.
- **`/workspace` is the agent's private clone,** in a named volume of its own
  (`<state volume>-<session id>`), new on every launch. It starts at the
  commit your checkout had at launch, on the branch `shotgun/<session id>`,
  with the `user.name`/`user.email` your own commits in this repo would get
  (or a `shotgun` placeholder when you have none). `origin` is `/host`.
- **Work reaches your repo only as commits, through `shotgun deliver`.** The
  agent's edits don't show up live in your checkout, and its uncommitted
  files stay in the session volume, where `shotgun deliver` checks for them
  before delivering anything.

Shotgun keeps a record of each session (its volume, branch and starting
commit) under `~/.config/shotgun/sessions/`, a protected path the sandbox
can never reach, so the agent can't forge where its work started or whether
it was delivered. Session volumes outlive the session; shotgun doesn't clean
them up.

`shotgun deliver [<repo>]` (default `.`) collects every session that has
ended and hasn't been delivered yet, and creates `shotgun/<session id>` in
your repo at the commit the agent's clone had checked out. It never prompts
and never touches a running session. Delivery:

- **refuses the whole batch while any session holds uncommitted work.**
  Before fetching anything, it checks every collected session's workspace
  for staged or unstaged changes, deleted or conflicted files, and untracked
  files that aren't ignored. If any session has some, or any existing
  workspace can't be checked reliably, nothing is delivered: no branch is
  created, no session (clean, empty or dirty) is marked delivered, session
  storage is left as it is, and `shotgun deliver` exits 2. Each dirty
  session is named in a warning, and each one that couldn't be checked gets
  its own error, so a failed check is never mistaken for uncommitted work or
  for a clean workspace. Refused sessions keep showing up in the pending
  sessions notice. Resolve the work inside the session workspaces, keep
  their storage, and run `shotgun deliver` again. Ignored untracked files
  (build output, caches) don't block delivery; tracked files count even if
  they match an ignore rule. The check covers the session's top-level
  Git-visible workspace, not nested repositories, ignored files, other
  branches or unreachable history, and your own checkout's uncommitted
  changes never block it.
- **creates branches only.** It never moves an existing branch (a
  `shotgun/<id>` that already exists elsewhere is refused, not
  fast-forwarded), and never touches or checks out the branch you're on.
- **runs nothing from the clone.** Before reading it at all, shotgun refuses
  a clone whose `.git` is a file or symlink, contains any symlink, or has a
  `commondir` or `objects/info/alternates` redirect, so nothing can be
  pointed at another repo on your machine. The workspace check then reads
  the clone's index, refs, local excludes and a few file-comparison
  settings as plain data into a disposable git dir of shotgun's own, with
  its own configuration and no system or global config, so the clone's
  hooks, fsmonitor, filters, includes and `core.worktree` never run or
  apply; settings it can't honor safely make the check fail rather than
  pass. Commits then arrive through a `git fetch` that runs none of the
  clone's hooks, fsmonitor or upload-pack hook, and every fetched object is
  fsck-checked.
- **fetches nothing from remotes** (submodule recursion is off).
- **is all or nothing until branches start landing.** If any session is
  dirty or can't be read, nothing is delivered; if creating a branch fails,
  the branches already created are listed before the error.

A session whose workspace is clean and that has no commits of its own is
marked delivered without a word, as is one whose volume is gone. Delivery
makes no promise about history or files beyond what it checks, and it
neither recovers missing storage nor cleans storage up.

**Guarantee:** a git-mode sandbox cannot write any part of the host repo,
working tree or git data included.

## Sandbox image

By default every sandbox runs the same image, `localhost/shotgun-agent:latest`
(built from `container/` — unchanged by any of this). A repo's `.pi-sandbox`
can point the sandbox at a different image, with **exactly one** of two keys;
setting both is a configuration error, and omitting both keeps today's
behavior untouched:

```toml
image = "quay.io/me/rust-dev:latest"      # run this image; pulled when missing
containerfile = "sandbox/Containerfile"   # build a per-repo image from this file
```

### `image`: run a named image

The named image is shown in the pre-launch summary and, when it is not
already on the host, pulled before launch. It is deliberately **not**
approval-gated: you run `shotgun` from the repo yourself, the name is printed
on every launch, and the other `.pi-sandbox` keys are trusted-or-validated
without prompts too. Naming an image grants no host reach a container run
does not already have.

### `containerfile`: build from a repo file

The Containerfile sits in the writable workspace, so building from it is a
capability grant — the same trust level as whitelisting host paths. The first
launch prints the recipe's instructions and asks `[y/N]`; a yes is saved in
`~/.config/shotgun/approvals.json` against the file's **exact bytes** (a
SHA-256 digest), and later launches are silent — they still rebuild the
image, but never re-ask while the bytes are unchanged. There is no caching
policy: the build runs on every launch (only podman's own layer cache makes
it cheap). Any byte change — an added, removed or reordered instruction —
re-prompts with a `+`/`-` diff of the change, and declining builds nothing
(the launch exits 2). With no terminal to ask on, a changed containerfile
refuses the launch instead of building unreviewed instructions.

The build context is the repo root, so the recipe can `COPY` repo files. The
digest the approval covers is the Containerfile's bytes only: files the
recipe `COPY`s and whatever its `RUN` commands download are **not** covered —
they can change (or be changed) between approvals without any re-prompt.

### The image contract

Whatever the recipe builds must satisfy what the launcher expects, because
repo-file ownership and (for compose profiles) nested-container plumbing
depend on it: the final stage must declare `USER dev` (uid/gid 65535),
`WORKDIR /workspace`, and `ENTRYPOINT ["/usr/local/bin/shotgun-entrypoint"]`.
Shotgun checks it twice, and refuses with the unmet expectation named:

1. **Text preflight**, before any prompt or build: the final stage's
   declared `USER`/`WORKDIR`/`ENTRYPOINT` directives. Heredoc bodies
   (`RUN <<EOF … EOF`) are content, not directives, so a `USER dev` line
   inside one does not count. This is early feedback only: text cannot show
   what the build actually produces.
2. **Built-image verification**, after every build and before launch, on the
   image's immutable ID (from the build itself, not the mutable
   `localhost/shotgun-<repo>:repo` tag). The image's metadata must say user
   `dev` (or `65535`), working directory `/workspace`, and exactly
   `["/usr/local/bin/shotgun-entrypoint"]` as entrypoint — exec form, so a
   shell-form `ENTRYPOINT` that passes the text check is refused here. Then a
   sealed probe container of that ID — no mounts, no network, every
   capability dropped, `no-new-privileges`, read-only root, a 30-second
   limit, removed on exit — runs the image's own `/bin/sh` and `id` to
   confirm its user really has uid/gid 65535, is named `dev` in the image's
   user database, and can execute the entrypoint. The probe gets strictly
   less than any launch profile, so verifying grants nothing. An image with
   no working `/bin/sh` or `id` cannot be checked and is refused.

The launch then runs that verified image ID, never the tag, so a
concurrent rebuild of the same repo cannot swap the image in between.

The probe trusts the image's own `sh` and `id` to report on themselves: it
catches recipe mistakes (an `adduser` that picked another uid, a missing or
non-executable entrypoint, an inherited user database), not an image built to
lie — which gains nothing, since the launch applies the same sandbox either
way. It does not check how the entrypoint behaves, or anything about images
named with the `image` key (only repo-built images are verified). The
approval prompt itself (you read the exact instructions before they ever
build) remains the control on what the recipe does.

`shotgun scaffold [--file <path>]` writes a contract-correct starting
Containerfile into the repo you are standing in and sets the `containerfile`
key. The scaffold is the default image's recipe with the customization points
marked (and the default image's companion files embedded), so it passes the
contract by construction. It is pure file work: no build, no prompt, no
approval record — the first launch treats the new file like any other
Containerfile.

**Not in this cycle:** no image publishing or pushing, no digest pinning, no
more than one image or Containerfile per repo, and no image caching or
pruning policy — the per-repo images shotgun builds
(`localhost/shotgun-<repo>:repo`) are never managed, pruned or
garbage-collected; remove them yourself with `podman rmi`.

## Forwarded agent config

Whatever agent runs in the image needs its configuration, so a small vetted
set of paths is forwarded read-only on every launch (`lib/shotgun/harness.rb`
is the source of truth — this section summarizes its audit):

- pi: `models.json`, `auth.json`, `settings.json`; the skills locations
  (`~/.agents/skills`, `~/.pi/agent/skills`), `themes/`, `extensions/`,
  `prompts/`.

`auth.json` is the practicality concession: without it the sandboxed agent
cannot make a single model call. Everything else on the list is inert
configuration or instructions. Credentials, SSH keys, git credentials, the
host agent's sessions and trust decisions, and podman/docker config are
protected paths and never forwarded. What is not on the list does not go
over; edits happen there first and are re-audited before forwarding.

Stow-style symlinked skill entries are resolved and mounted individually
(dangling entries are skipped), and every symlink is checked: a link that
resolves to `$HOME`, its ancestors, or a protected path refuses the launch.

## `compose`

`repo` plus a container engine *inside* the sandbox. The agent's container
tooling talks only to that nested engine (via an in-sandbox `DOCKER_HOST`), so
any `volumes:` entry can only bind-mount paths that exist inside the sandbox.
`volumes: ./app:/app` works; `volumes: /home/you/.ssh:/root/.ssh` has nothing
to mount.

Detected when the repo root has a compose file (`compose.yml`,
`compose.yaml`, `docker-compose.yml`, `docker-compose.yaml`). A lone
`Dockerfile`/`Containerfile` doesn't count — it is usually a deploy artifact
(`rails new` ships one). To build images in the sandbox anyway, pin
`profile = "compose"` in `.pi-sandbox`.

**Guarantee:** the whitelist survives compose. Accept slightly uglier I/O and
occasionally flaky file watchers — that trade is in scope, hardening parity
with a host engine is not.

## `gui`

`repo` plus a Wayland socket passthrough. **A Wayland socket is a hole (input,
clipboard, surfaces). The guarantee is: cannot see other repos — not: cannot
pester the compositor.** This profile is weaker by design and documented as
such; brokered compositor isolation is out of scope.

Optional X11 fallback (`allow_x11`) mounts `/tmp/.X11-unix` read-only when a
client app needs it.

## `gui-compose`

GUI client plus compose dependencies. Both of the above — Wayland socket and
nested engine. The heavy profile; never the default.

## Overrides and approval

A repo can commit a `./.pi-sandbox` file to pin a profile or whitelist extra
paths:

```toml
profile = "compose"
paths = ["tmp/", "~/.bundle"]
```

`.pi-sandbox` sits in the writable `/workspace`, so the agent can edit it. Any
request beyond the auto-detected default (a pinned profile that differs from
detection, or a `~/...` path, which mounts read/write) needs your approval
before launch. Shotgun prints the exact request and asks `[y/N]`. A yes is
saved in `~/.config/shotgun/approvals.json`, keyed by the repo and the exact
request (resolved profile plus each path and where it resolves), so the next
launch doesn't ask. If anything in the request changes, including the detected
profile under it, shotgun asks again. With no terminal to ask on, it refuses to
launch. `shotgun --yolo <repo>` (or `shotgun run --yolo <repo>`) approves
without asking and saves nothing. The approval store is a protected path: no
whitelist or repo may reach `~/.config/shotgun`.
