# Shotgun capability profiles

Shotgun runs the agent process tree inside a sandbox whose only writable host
path is the repo, plus a per-project named volume for agent state. Today the
only sandbox backend is rootless Podman, so the sandbox is a rootless Podman
container, and the guarantees below are the ones Podman keeps; see [Backends
and their guarantees](#backends-and-their-guarantees). The profile decides
what extra reach, if any, the sandbox gets.

## `repo`

The default. Repo mounted read/write at `/workspace`; agent state in a named
volume. Nothing else from `$HOME` is writable, no host container socket. TUI
apps need nothing special beyond a real PTY. Standard container-to-host
networking reaches host ports — use this when a stack already runs on the
host. That means services bound to all interfaces (`0.0.0.0`, the default
for `podman run -p` and `docker run -p`), through `host.containers.internal`;
one bound only to `127.0.0.1` is not reachable. Network egress is
**unbounded by default** in every profile, and includes the host's private
networks (LAN, VPN, tailnet), not only the internet; see
[Network egress](#network-egress) for the opt-in allowlist (under it, host
ports are out of reach too).

The sandbox runs with no capabilities and no way to gain any
(`--cap-drop=all`, `--security-opt no-new-privileges`), git mode included,
for every agent and every image: a setuid-root program in the image runs as
the plain sandbox user, so `sudo`, `su` and the like don't work in a
session. Install what the session needs when the image is built. Unprivileged
user namespaces still work, so an agent's own sandbox (Codex's bubblewrap)
does too. `gui` is the same; `compose` and `gui-compose` can't be (see
[`compose`](#compose)).

The git dir's `hooks/` and `config` (and `config.worktree` files, when
`extensions.worktreeConfig` is on) are mounted read-only, as is a linked
worktree's `.git` file, so the agent can't plant code for host git to run.
The same goes for every submodule git dir that exists at launch under
`.git/modules/` (nested submodules and a linked worktree's own submodules
included), since host `git status` recurses into submodules. A submodule the
agent adds during the session gets no such mount.
A `core.hooksPath` that resolves (`~/`, relative to the work tree, symlinks
followed) to a directory inside the repo, such as `.githooks/`, is mounted
read-only too, for the main git dir, each linked worktree and each submodule (a `config.worktree` value counts too); shotgun creates it
on the host if it is missing. The tradeoff is that the agent can't edit
in-repo hooks; change them on the host. A hooks path outside the repo needs
no mount, and one that is the repo root or its git dir is refused.
Files the config (or a `config.worktree`) pulls in through `include.path` or
`includeIf.*.path` (nested ones too; conditions are not evaluated) are mounted read-only the same
way when they sit in the repo or the git dir, and created empty if missing,
since host git would run what keys like `core.fsmonitor` in them name. One
that is the repo root or its git dir, or reaches `$HOME`, is refused.
Git inside the sandbox can still commit, but commands that write config
(`git remote add`, `git push -u`) fail there; run them on the host.

On SELinux hosts every profile mounts the repo with the shared label (`:z`),
not a private one, so several sessions on one repo, or a session on the main
checkout next to worktree sandboxes, can all keep using it. A private label
would let only the most recent container in. The tradeoff is that SELinux
doesn't keep other containers out of the repo; isolation comes from shotgun
mounting it only into its own sandboxes.

A mount can't pin a path that doesn't exist yet, so shotgun also checks the
workspace's git metadata **on the host**, by reading files (it never runs
git on the repo to do it):

- **Before launch**, it refuses a repo whose git dir redirects host git
  elsewhere: a `commondir` file in a main checkout's `.git` (git never
  writes one there), or a linked worktree whose `commondir` no longer leads
  back to the common dir holding its `worktrees/<name>` entry, or whose
  common dir has a `commondir` of its own. The refusal names the file;
  read it with `cat` and remove it if you didn't put it there. This applies
  in git mode too.
- **After the session**, it compares the workspace with a snapshot taken
  just before the agent started and warns, listing each path, about any
  new, changed or removed `.git` directory, `.git` file or `.git` symlink
  anywhere in the workspace, any new bare repository, any new submodule git
  dir under `.git/modules/`, a changed config, `commondir` or hook in an
  existing nested repo, a changed `commondir` redirect, and any directory
  that became unreadable (so couldn't be checked). Don't run git in or
  under a listed path until you've read what's there. This covers a nested
  repo the agent `git init`s in a plausible-looking `vendor/` dir, a `.git`
  created in a directory that had none, and a submodule planted with a
  gitlink and `.gitmodules` entry.

Limits: the post-session warning is a warning, not a block, and it only
runs when shotgun itself sees the session end; if the shotgun process is
killed (closing its terminal, say), nothing is reported, though a planted
`commondir` still refuses the next launch. The scan prunes nothing (skipping
`node_modules/` or `vendor/` would make them hiding places), so it costs one
directory listing per workspace directory, about a second per 40,000
directories, before and after each session. It looks for git dirs, not for
everything git could be tricked by: it doesn't follow symlinks out of the
workspace, and it doesn't vet the contents of a pre-existing nested repo
beyond its config, `commondir` and hooks. Git mode needs none of this after
the session: nothing of the host repo is writable there.

**Guarantee:** the agent cannot write outside the repo (or read `$HOME` beyond
the vetted list below) and cannot exec against a host container engine.

### `repo` with `git = true`

A repo can ask for git mode in `.pi-sandbox` (`git = true`). Like a profile
pin, it needs your one-time approval before launch, and it is refused on any
profile but `repo`. The host can ask for the same with `--git`: git mode
only narrows what the sandbox can do to your checkout, so the flag needs no
approval, works with `--headless` and covers a `.pi-sandbox` `git = true`;
it is refused on any profile but `repo` too (exit 2, `refusal:
"git_needs_repo_profile"` on the `exit` event, as for `git = true`). In git
mode the sandbox is laid out differently:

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
it was delivered. Session volumes outlive the session until you remove
them: `shotgun deliver --clean` removes the volumes of the sessions it just
delivered, and `shotgun clean` removes delivered ones (and ones where no
agent ever ran) after a y/N, or with `--yes`. Undelivered work is removed
only by `shotgun clean --all` with a `y` typed on a terminal; `--yes` never
covers it.
Before you discard an undelivered session, `shotgun clean` names its other
branches on its row (`other branches: experiment, fix-x`), read from the
session's branch list through the same read-only upload-pack path delivery
uses; it never copies the session's commits into your repo, and says `could
not be read` when the clone isn't safe to read.

Git mode works on a linked worktree (a checkout made with `git worktree
add`, whose `.git` is a file). The session starts at the worktree's own
commit, and its common git dir is mounted read-only where the `.git` file
points. Delivered `shotgun/<session id>` branches land in that shared git
dir, so every checkout of the repo sees them, and neither checkout's branch
moves. A worktree made with relative paths whose git dir would land on a
path the sandbox uses itself (`/workspace`, `/host`, `/home/dev/.pi`, or a
directory above one of them) is refused before launch; move it or recreate
it with absolute paths. This holds outside git mode too.

`shotgun deliver [<repo>]` (default `.`) collects every session that has
ended and hasn't been delivered yet, and creates `shotgun/<session id>` in
your repo at the commit the agent's clone had checked out. It never prompts
and never touches a running session. Delivery:

- **holds back any session that holds uncommitted work.**
  Before fetching anything, it checks every collected session's workspace
  for staged or unstaged changes, deleted or conflicted files, and untracked
  files that aren't ignored. A session that has some, or whose existing
  workspace can't be checked reliably, is held back whole: it is not
  fetched, no branch is created for it, it is not marked delivered, its
  storage is left exactly as it was (its record gains only a held-back note), and `shotgun deliver`
  exits 2. The other sessions still deliver. Each dirty session is named in
  a warning, and each one that couldn't be checked gets its own error, so a
  failed check is never mistaken for uncommitted work or for a clean
  workspace. Each held-back session's warning also shows its workspace path
  and a read-only way to look at it (a `podman unshare ls -lAb -- <path>` listing; it suggests no way to
  print file contents, since that could emit agent-written terminal escapes
  or follow symlinks). Shotgun never suggests
  running Git on the host inside a workspace, because that would run
  agent-written config and hooks. Held-back sessions are noted in their record as held back, and the launch
  notice then lists them apart from sessions awaiting delivery (it never
  inspects a workspace itself); cleanup treats them as undelivered. Resolve the work inside
  the session workspaces, keep their storage, and run `shotgun deliver`
  again. Ignored untracked files (build output, caches) don't hold a session
  back; tracked files count even if they match an ignore rule. The check
  covers the session's top-level Git-visible workspace, not nested
  repositories, ignored files, other branches or unreachable history, and
  your own checkout's uncommitted changes never hold anything back.
  Discarding a held-back session loses its uncommitted work and needs
  `shotgun clean --all`.
- **keeps the agent's other branches too.** Each other branch in the
  session's clone that holds commits not on `shotgun/<id>` or the session's
  starting commit is created as `shotgun/<id>-<name>` (the clone's own
  `shotgun/<id>`, if the agent switched away from it with commits on it,
  becomes `shotgun/<id>-shotgun/<id>`). They are listed under the session as
  `also kept:` and counted in the footer as `extra recoverable`; they are
  never merged into anything. Branches whose commits are all already
  covered are left out, and a session with some says so on its own line
  (`skipped N branches already on shotgun/<id> or the base`); a branch still
  at the starting commit, like the copy of your branch every clone begins
  with, is not counted. Tags, stashes and commits on no branch are not
  kept. A session is marked delivered only once its `shotgun/<id>` and
  every such branch exist; a branch that lands stays, so a rerun picks up
  where it left off without duplicating anything. A session whose own
  checked-out branch has no new commits but whose other branches do gets no
  `shotgun/<id>`: its row reads `no commits on the checked-out branch`,
  followed by the extra branches it kept. If any of the clone's branches
  can't be read (one broken branch ref is enough to make git refuse to
  list them all), delivery reads only the checked-out commit, still creates
  `shotgun/<id>` when it has new commits, and prints `other branches could
  not be read; session left undelivered` under the session: the session
  stays pending (so `shotgun clean` keeps warning about it and
  `deliver --clean` keeps its storage), the failure is named on stderr like
  any other (`shotgun: session <id>: other branches could not be read; left
  undelivered`) and `shotgun deliver` exits 2.
- **creates branches only.** It never moves an existing branch (a
  `shotgun/<id>` or `shotgun/<id>-<name>` that already exists elsewhere is
  refused, not fast-forwarded, and its session stays pending), and never
  touches or checks out the branch you're on.
- **runs nothing from the clone.** Before reading it at all, shotgun refuses
  a clone whose `.git` is a file or symlink, contains any symlink, or has a
  `commondir` or `objects/info/alternates` redirect, so nothing can be
  pointed at another repo on your machine. The workspace check then reads
  the clone's index, refs, local excludes and a few file-comparison
  settings as plain data into a disposable git dir of shotgun's own, with
  its own configuration and no system or global config, so the clone's
  hooks, fsmonitor, filters, includes and `core.worktree` never run or
  apply; settings it can't honor safely make the check fail rather than
  pass. Commits then arrive through one `git fetch` of the clone's `HEAD`
  and branches that runs none of the clone's hooks, fsmonitor or
  upload-pack hook, and every fetched object is fsck-checked.
- **fetches nothing from remotes** (submodule recursion is off).
- **works per session.** A dirty or unreadable session is held back and the
  rest are delivered. A session whose fetch or branch creation fails is
  skipped and stays pending while the others still land; every failure and
  every held-back session is listed together and `shotgun deliver` exits 2.

A session whose workspace is clean and that has no commits on any branch is
marked delivered without a word, as is one whose volume is gone. Delivery
makes no promise about history or files beyond what it checks, and it
never recovers missing storage; it removes storage only with `--clean`, and
then only that of the sessions it just marked delivered.

**Guarantee:** a git-mode sandbox cannot write any part of the host repo,
working tree or git data included.

#### Signed agent commits

A git-mode repo can also ask for its agent's commits to be signed, with a
dedicated agent key that Shotgun manages, never one of yours:

```toml
# ./.pi-sandbox
git = true
signing = true
```

Create the key once with `shotgun signing create --name NAME --email EMAIL
[--expires 30d]`, and register the public key it prints on your forge as a
*signing* key. `shotgun signing status` shows it; `shotgun signing remove`
deletes it (remove it from your forge too), including a store whose
`key.json` is malformed, and also removes the podman copies of ended sessions
that a killed launcher left behind (sessions still running keep theirs).
Rotating is `remove`, then `create`. `signing = true` needs git mode, from
`git = true` or the host's `--git` flag; with neither it is refused (exit 2).
`--git` supplies git mode only: signing still needs your one-time approval
like any other grant (see [Overrides and
approval](#overrides-and-approval)).

- **What is handed in.** The agent's private key, as a file at
  `/run/secrets/shotgun-signing-<session id>`, owned by `dev` with mode
  0400. It is **readable inside** the session by anything that runs there:
  the agent, its tools, the repo's own scripts. Nothing else is added: no
  host path, no host socket, nothing under `/workspace`, `/home/dev` or the
  persistent `.pi` volume, and the key never appears in the container's
  arguments or environment. None of your own keys, `ssh-agent` or
  `gpg-agent` ever reach the sandbox.
- **Where it lives on the host.** Shotgun's store,
  `~/.local/share/shotgun/signing/` (directory 0700, key 0600, no
  passphrase), is a protected path: no whitelist or repo may reach it. Each
  signing session gets its own copy as a Podman secret named
  `shotgun-signing-<session id>`, created after approval, just before the
  container starts. While that secret exists, Podman's file driver keeps
  the key unencrypted (base64 in a 0600 file) in
  `~/.local/share/containers/storage/secrets/filedriver/secretsdata.json`;
  `~/.local/share/containers` is a protected path too. Inside the container
  the copy sits on a tmpfs.
- **When the copy is removed.** When the session ends, however it ends.
  When the launcher itself is gone (a SIGKILL, a crash), `shotgun stop` or
  `shotgun kill` removes it, and `shotgun clean` sweeps any copy whose
  session has ended or that no session record names. Shotgun's store keeps the only lasting copy.
- **Egress.** Without the [egress allowlist](#network-egress), the agent can
  send the key anywhere, so a signing launch without it says so in the
  summary. The allowlist narrows that but does not close it: **even
  allowlisted hosts can carry the key out** (a push to a forge, a package
  registry, an API the agent is allowed to call). Signing is recommended
  together with the allowlist, not required.
- **Author and committer** in the clone are both the agent identity from the
  key (`user.name` and `user.email` are set to it instead of yours), and the
  clone signs every commit and tag by default (`gpg.format ssh`,
  `commit.gpgsign`, `tag.gpgsign`). The agent controls its clone, so it can
  turn signing off; `shotgun deliver` reports what actually arrived.
- **Expiry** is checked at launch only: the key is usable through its
  expiry date and refused the day after. A running session keeps working
  past it. Within 7 days of expiry the summary and `shotgun signing status`
  say how many days are left. A missing or expired key refuses the launch
  before anything is asked or started, naming the fix (`shotgun signing
  create`, after `shotgun signing remove` for an expired one); Shotgun never
  falls back to unsigned commits. The date is Shotgun's promise about when
  it stops handing the key out, not about when signatures stop verifying:
  forges don't expire SSH signing keys, and revoking one there is yours to
  do.
- **Delivery** checks every delivered commit on the host against the public
  key recorded with the session (so a later rotation doesn't change the
  verdict) and adds it to the branch's line: `3 commits, all signed by agent
  key`, `2 commits, 1 unsigned`, `4 commits, 1 unsigned, 1 not signed by
  agent key`, and so on. Each other branch kept as `shotgun/<id>-<name>` is
  checked the same way on the commits its `also kept:` line counts, and
  that line carries the same wording (`(2 commits, 1 unsigned)`), even when
  the session has no `shotgun/<id>`. Unsigned commits are reported, never held back. If
  the host can't verify signatures, delivery says `signatures not checked
  (<reason>)`, for example `(ssh-keygen not found)` or `(timed out)`, records
  the reason with the session as `{"unchecked": "<reason>"}`, and still delivers. The check gives up after 60
  seconds.

**What the signature means.** A Verified badge invites more trust than it
has earned:

- **It does mean** the commit was made by something holding the agent key: a
  Shotgun session, unless the key has leaked.
- **It does not mean** a human reviewed the commit, or that the commit was
  made inside the sandbox. The key is readable from inside the session and
  can be copied out, so treat it as something that will eventually leak.
- **The real controls** are a distinct identity, a short expiry, and easy
  removal. A passphrase is not one of them: an unattended agent needs the
  unlocked key, so whatever can steal the key could also use it.

## Secret files in the repo

The repo is mounted into every sandbox, and its working tree often holds
secrets the agent has no business reading: `.env` files with API keys and
database passwords, a Rails `config/master.key`. In **every profile**, and
in git mode too, shotgun covers each such file with an **empty read-only
overlay** before the agent starts:

- `cat .env` prints nothing. Writing, `chmod`, `rm` and `mv` on it fail, and
  the file on the host is untouched.
- A masked directory is an empty read-only directory: none of its files show
  through, and nothing can be created in it.
- In git mode the overlays sit on `/host`, the read-only checkout. The
  private clone at `/workspace` only ever holds committed files.
- The pre-launch summary (and the `SHOTGUN_NO_LAUNCH` dry run) lists every
  masked path as `masked (empty, read-only): <path>`.
- Nested containers in `compose` and `gui-compose` see the same empty file
  when they mount `/workspace`. The kernel refuses the ways around it from
  inside the sandbox: unmounting an overlay, or binding `/workspace`
  without the mounts on top of it.

**Masked by default** (a name without a `/` matches at any depth; one with a
`/` is anchored at the repo root, and `**/` spans directories): `.env`,
`.env.*` (but not `.env.example`, `.env.sample` or `.env.template`),
`**/config/master.key`, `**/config/credentials/*.key`, private SSH keys
(`id_rsa`, `id_dsa`, `id_ecdsa`, `id_ed25519`), `*.p12`, `*.pfx`, `.netrc`,
`.git-credentials` and `.pgpass`, and Claude Code's uncommitted project
settings, `**/.claude/settings.local.json`. The defaults match files only, so a Python
virtualenv named `.env/` keeps working. Nothing under `.git` is masked.

**Claude Code's `.claude/settings.local.json` is the one exception to
"empty and read-only".** Claude applies the `env` in it to itself and to every
command, hook and MCP server it runs, so a token kept there would become the
sandboxed agent's own. But Claude also saves your choices there (which
`.mcp.json` servers you approved), and couldn't in a read-only file. So each
session gets a **writable file of its own** in its place, starting as `{}`:
what is written there lasts until the session ends and never reaches the
repo's file. It is listed as `masked (as {}, writable, this session only):
<path>`. A `.pi-sandbox` `mask` pattern that matches it makes it empty and
read-only instead; `unmask` exposes the real one, like any default.

`.pi-sandbox` can change the list:

```toml
mask = ["secrets/", "*.jks"]   # cover more files or directories
unmask = [".env.test"]         # expose files a default would cover
```

`mask` only narrows what the agent sees, so it needs no approval. `unmask`
exposes a secret, so it is a request like a `~/...` path: shotgun shows the
patterns and the files they expose now, asks `[y/N]`, and remembers the
approved patterns. A headless launch never approves it. A file matched by
both `mask` and `unmask` stays masked.

A matched symlink whose target is in the repo masks the target. One that
points out of the repo is left alone, since its target isn't mounted, and
the summary says so (`not masked: <path> (symlink out of the repo…)`).

The empty file every overlay binds is `~/.cache/shotgun/empty`, created by
shotgun, kept read-only and checked before every launch: a symlink, a
non-empty file or one that reaches a protected path refuses the launch.
The writable overlays are 0600 files in the session's own directory under
`~/.local/state/shotgun/session-files`, a protected path, removed when the
session ends (or by `shotgun stop` or `clean` after a killed launcher).

**Limits.** The list is resolved once, at launch:

- **A secret file created during the session is not masked**, whether the
  agent or a host tool creates it.
- **A host program that saves a masked file by writing a new file and
  renaming it over the old one** (many editors and secret managers do)
  detaches the overlay, and the new content is readable in the sandbox for
  the rest of the session. Saving in place keeps the overlay. Edit secrets
  between sessions, or relaunch afterwards.
- **Only the working tree is masked.** A secret that was ever committed is
  in the git objects, readable with `git show` (and cloned into git mode's
  private clone).
- A tracked file that is masked looks emptied to git inside the sandbox; an
  agent that commits everything (`git add -A`) would commit it empty.
- A hard link to a secret under another name is not found.
- A masked path whose name contains `:` or `,` can't be expressed in
  podman's mount syntax, so the launch is refused, naming the file.

**Guarantee:** a secret file that matches the list when the session starts
reads as empty inside the sandbox (Claude's local settings: as the session's
own file) and can't be changed from it.

## Network egress

**By default egress is unbounded:** in every profile the sandbox reaches
whatever the host's network can, so whatever the agent can read it can send
anywhere. The allowlist below is **off unless you turn it on**.

That is **not only the internet**. Sandbox traffic leaves through the host's
own connections, so with no prompt it also reaches:

- **The host's private LAN** (`10.x`, `172.16.x`, `192.168.x`): the router's
  admin page, other machines' services.
- **The host's VPN and tailnet** (Tailscale's `100.64.0.0/10`, and whatever
  else the host has a route to), on any port, SSH included. The sandbox
  resolves names the way the host does, so MagicDNS and split-DNS names
  resolve too.
- **Host services bound to all interfaces or to a non-loopback address**,
  through `host.containers.internal` or the host's tailnet address. A service
  bound only to the host's `127.0.0.1` is not reachable.

Shotgun has no way to block only the private networks; the allowlist is what
closes them.

Turn it on from the host with a flag, or from the repo:

```sh
shotgun --egress <repo>          # also: shotgun run --egress <repo>
```

```toml
[egress]
policy = "allowlist"             # "open" (the default) or "allowlist"
allow = ["*.mycorp.example"]     # hosts added to the built-in list
defaults = false                 # optional: drop the built-in list, keep only `allow`
```

Under the policy the sandbox is **deny-by-default**. It runs on its own
internal podman network with no route out; the only other host on that
network is a proxy that allows listed hosts on ports **443 and 80** and
refuses everything else with `403`. The control is the network, not the
`HTTP_PROXY` variables shotgun sets for convenience (`HTTP_PROXY`,
`HTTPS_PROXY`, lower-case too, and `NO_PROXY=localhost,127.0.0.1,::1`):

- `curl https://api.anthropic.com` connects through the proxy;
  `curl https://example.com` gets `403` from it.
- A program that ignores the proxy variables (`curl --noproxy '*'`, a raw
  socket to `1.1.1.1:443`) fails with `Network unreachable`.
- DNS fails: the sandbox's resolver is `127.0.0.1`, where nothing listens,
  and a query to `8.8.8.8` has no route. Nothing needs it: the proxy
  resolves names itself.
- The sandbox can't change its own routes or addresses, even as root in a
  nested engine.
- **Nested containers in `compose` and `gui-compose` are covered too**: they
  reach the network through the outer sandbox's, so a direct connection or
  DNS query fails there as well, and podman passes the proxy variables into
  them. Image pulls inside the sandbox go through the proxy.
- The proxy resolves each name once, connects only to an address it checked,
  and refuses an allowed name that resolves to loopback, link-local,
  multicast or one of its own networks, whatever the allowlist says.
- **An allowed name that resolves to a private address is refused**, under an
  exact entry or a wildcard: `10.0.0.0/8`, `172.16.0.0/12`,
  `192.168.0.0/16`, `100.64.0.0/10` (tailnets), `fc00::/7`, and IPv6
  addresses that carry one of those IPv4 ranges. To let it through, list the
  address as well, and the proxy allows exactly that one:

  ```toml
  [egress]
  policy = "allowlist"
  allow = ["corp.example", "10.1.2.3"]   # the name, and the address it resolves to
  ```

  The `403` and the line after the session name the address to add. Under
  `--egress` the address needs approval like any other added host. It also
  opens that address by itself, and to every other allowed name that
  resolves to it. When a name has several addresses, the first permitted one
  is used.

**Built-in list:** the model APIs (`api.anthropic.com`, `api.openai.com`),
RubyGems (`rubygems.org`, `index.rubygems.org`), npm and yarn
(`registry.npmjs.org`, `registry.yarnpkg.com`, `repo.yarnpkg.com`), GitHub
(`github.com`, `codeload.github.com`, `objects.githubusercontent.com`), and
container registries with their download CDNs (Docker Hub: `docker.io`,
`registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com`,
`production.cloudfront.docker.com`; `ghcr.io`,
`pkg-containers.githubusercontent.com`; `quay.io`, `*.quay.io`).

**Agent hosts:** with `--agent claude` or `--agent codex` (see
[Agents](#agents)) the agent's own hosts are allowed too, even with
`defaults = false`, and listed on their own summary line
(`egress allow (codex): …`): Claude Code `api.anthropic.com`,
`platform.claude.com` (token refresh); Codex `api.openai.com`,
`chatgpt.com` (a ChatGPT sign-in's backend), `auth.openai.com` (token
refresh). They are part of the agent, not a grant. What else an agent
reaches for (plugin marketplaces on GitHub, Codex's experiment and asset
hosts) is refused and named after the session; neither agent needs it to
work.

**Host syntax:** an exact name (`api.example.com`), an IPv4 or IPv6
address (no ranges), or `*.example.com`, which matches every subdomain but not `example.com` itself.
Ports, schemes, paths, `*` and single-label wildcards such as `*.com` are
refused.

**Approval.** Turning the policy on or narrowing it needs no approval:
every allowlist is narrower than open egress. `--egress` is the host's own
policy and wins over the repo: under it, `policy = "open"` is ignored (the
summary says so), and an `allow` host that is not on the built-in list is a
request like a `~/...` path (`egress allow beyond --egress: <host>`), asked
`[y/N]` once and never approved by a headless launch.

**Visibility.** The pre-launch summary and the `SHOTGUN_NO_LAUNCH` dry run
show `egress: open (unrestricted; …)` or `egress: allowlist via proxy
(--egress|.pi-sandbox)` and the allowed hosts. When the session ends,
shotgun names each host the proxy refused
(`shotgun: egress refused example.com:443`) and what to add to allow it.

**Lifecycle.** The network (`shotgun-egress-<hex>`) and the proxy container
of the same name are created right before the sandbox starts and removed
when it ends, also after a closed terminal (`SIGHUP`/`SIGTERM`). If shotgun
itself is killed with `SIGKILL`, the next `--egress` or allowlist launch
removes leftovers no sandbox uses any more. The dry run creates nothing.
The proxy gets no mounts, no host sockets and nothing of `$HOME`: only the
listen address and the allowlist. It runs from the default agent image
(`localhost/shotgun-agent:latest`) even when `.pi-sandbox` names another
image, so that image must be built from a current `container/`.

**Limits.**

- **Off by default.** The repo's `.pi-sandbox` is agent-editable, so a
  policy set only there can be turned off for the next launch. Pass
  `--egress` when it must hold.
- **An allowed host that accepts data is still a channel**: a model API
  with a forwarded key, a push to GitHub with a token, a package publish.
  The policy bounds where data can go, not what an allowed host accepts.
- Only ports 443 and 80: no SSH or `git://` remotes (use https), no other
  ports.
- Tools that ignore proxy variables fail rather than leak; some need
  configuring to use the proxy.
- Plain `http://` goes one request per connection, to the host its URL
  names: a `Host` header naming another host is refused (no reaching a
  different site behind an allowed address), as is a chunked request body,
  and anything pipelined after the request is dropped.

**Guarantee:** under the policy, the sandbox and every container nested in
it can open connections only to the allowed hosts, on 443 and 80, through
the proxy; nothing else leaves, DNS included.

## Resource limits

Every launch, in every profile, runs under memory, CPU and pids limits, so
a runaway test run, a browser leak or a fork bomb is contained in the
sandbox instead of starving the host:

| Limit | Default | Flag |
|---|---|---|
| memory | half the host's memory (whole GiB), **no swap** beyond it | `--memory <size>` (`512m`, `8g`) |
| CPUs | three quarters of the host's CPUs | `--cpus <n>` (`1.5` ok) |
| pids (processes and threads) | 4096 | `--pids-limit <n>` |

`max` lifts a limit (`--memory max`). The flags are the host's own choice:
no approval, any value, fine with `--headless`. A repo can only lower them:

```toml
[limits]
memory = "4g"
cpus = 2
pids = 1024
```

`.pi-sandbox` sits in the writable workspace, so a value above the default
is capped to the default (the summary says so); raise a limit with the flag.
The summary shows the limits and where each came from, and the record and
`launch` event carry them (`limits`).

**Guarantee:** the sandbox's cgroup carries the limits, and everything the
sandbox starts lives below it, **nested compose containers included**: the
kernel charges their memory, CPU and tasks to the sandbox's limits. Memory
past the limit is handled by the OOM killer inside the sandbox: whatever it
kills is in the sandbox, and the host and other sessions don't feel it. Not
covered: disk use (volumes and the repo have no quota), and several sessions
together, each within its own limits, can still add up to the whole host;
pass lower limits when running many. Podman needs the `memory`, `cpu` and
`pids` cgroup controllers delegated to your user (systemd does this by
default on cgroups v2); without one, pass `max` for that limit.

**Which process the OOM killer takes.** The kernel kills the process with
the highest OOM score, which is mostly its size. Left alone, that is often
the agent itself, the biggest process in a session. It can also kill a
second process when the first one's memory isn't freed yet (another
process hits the limit in that moment), and that one is the largest left,
often the agent again. So shotgun gives the work the agent starts the
highest score (`oom_score_adj` 1000), and the agent keeps the score it
started with. Raising a score needs no privilege, so this holds rootless
and in every profile.

- **Covered: nested containers.** The default image's nested engine starts
  every container at 1000 (`container/containers.conf`).
- **Covered: commands the agent runs through bash**, and everything they
  start. The launcher sets `BASH_ENV` in the sandbox. bash reads it as it
  starts, before running anything, and raises its own score. sh (dash, ash,
  or bash as `sh`) doesn't read it, so the agent, started through sh, stays
  where it was. pi and Claude Code run their tool commands with `bash -c`.
  Codex runs them in dev's shell from the user database, which is bash in
  the default image.
- **Not covered: processes an agent starts without bash.** That means an
  agent's own helpers, language servers and MCP servers, and commands run
  through `sh` or another shell. They keep the agent's score, so the kernel
  picks between them and the agent by size, as before.
- **Not covered: commands inside Codex's own sandbox.** Its bubblewrap
  sandbox mounts `/proc` read-only, so the raise can't be made there. Codex
  commands are covered only when Codex runs them outside its sandbox
  (`sandbox_mode = "danger-full-access"`, `--dangerously-bypass-approvals-and-sandbox`,
  or a command it escalates). Any agent sandbox that mounts `/proc`
  read-only loses the raise the same way. Claude Code's optional sandbox
  hasn't been checked.
- **Repo images** (`image`/`containerfile`) get the `BASH_ENV` raise if
  they have bash, since it's set by the launcher and needs no file in the
  image. Nested containers are raised only if the image's
  `containers.conf` sets `oom_score_adj` (the scaffold's does). Codex
  commands are raised only if dev's shell is bash (`adduser -s
  /bin/bash`, as the scaffold does). A `BASH_ENV` the image sets itself is
  replaced.

One gap remains in that second kill: if no raised process is left by
then, the agent is the largest one left and can be killed. That happens
when the hog was its tool call's only process. For a single command, bash
replaces itself with the command, so no raised shell stays behind it.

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

The approval and the image tag are per repo path. A new linked worktree of
the same repo is a new path: it asks again (a headless launch exits 75), and
its build gets a tag of its own, though podman's layer cache makes the build
itself cheap when the recipe and the files it copies are unchanged.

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
   declared `USER`/`WORKDIR`/`ENTRYPOINT` directives (`ENTRYPOINT` must be
   exactly `["/usr/local/bin/shotgun-entrypoint"]` in exec form; shell form
   or extra arguments are refused here, before any build). Heredoc bodies
   (`RUN <<EOF … EOF`) are content, not directives, so a `USER dev` line
   inside one does not count. This is early feedback only: text cannot show
   what the build actually produces.
2. **Built-image verification**, after every build and before launch, on the
   image's immutable ID (from the build itself, not the mutable
   `localhost/shotgun-<repo>:repo` tag). The image's metadata must say user
   `dev` (or `65535`), working directory `/workspace`, and exactly
   `["/usr/local/bin/shotgun-entrypoint"]` as entrypoint — exec form, so a
   shell-form `ENTRYPOINT` is refused here too, should it get past the text check. Then a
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
Containerfile. Commented hints in it show what to add for an app's stack
(a Rails app's Ruby base, native-gem build deps, Chromium, Postgres and
Redis servers) and for the other agents (Claude Code, Codex), which the
scaffold doesn't install. [services.md](services.md) walks through running
an app's database and cache inside such an image on the `repo` profile,
compared with compose.

**Signing needs `ssh-keygen`.** A `signing = true` session signs with
git's SSH signing, which runs `ssh-keygen` inside the sandbox. The default
image and the `shotgun scaffold` recipe install it (`openssh-keygen` on
Alpine). A repo's own image without it stops before the clone is made: the
sandbox prints a `shotgun: signing = true needs ssh-keygen in the image; …`
message and exits 127. As with agents, the check happens in the sandbox;
shotgun never probes a named image.

**Not in this cycle:** no image publishing or pushing, no digest pinning, no
more than one image or Containerfile per repo, and no image caching or
pruning policy — the per-repo images shotgun builds
(`localhost/shotgun-<repo>:repo`) are not garbage-collected (`shotgun clean
--everywhere` only untags redundant tags); remove images yourself with
`podman rmi`.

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
host agent's sessions and trust decisions, herdr's config and state
(`~/.config/herdr`, `~/.local/state/herdr`, which hold its control sockets), and
podman/docker config are
protected paths and never forwarded. What is not on the list does not go
over; edits happen there first and are re-audited before forwarding.

Stow-style symlinked skill entries are resolved and mounted individually
(dangling entries are skipped), and every symlink is checked: a link that
resolves to `$HOME`, its ancestors, or a protected path refuses the launch.

## Agents

Pi is the default agent and launches exactly as it always has. Claude Code
(`claude`) and Codex (`codex`) are built in too; pick one per launch:

```sh
shotgun --agent claude <repo>                        # interactive Claude Code
shotgun --headless --agent claude <repo> -- claude -p "fix the failing spec" --permission-mode acceptEdits
shotgun --agent codex <repo> -- codex exec --sandbox workspace-write "…"
```

`--agent` is the host's own choice: it needs no approval and works with
`--headless`. A repo can name its agent too:

```toml
agent = "claude"     # pi (the default), claude or codex
```

The flag wins over the repo. Because `.pi-sandbox` is agent-editable and
choosing an agent forwards that agent's credentials, a repo choosing
anything but pi is a request like a `~/...` path (`agent: claude (forwards
read-only: …)`), asked `[y/N]` once and never approved by a headless launch. With no command after the repo the sandbox runs the agent
itself; with one, that command runs as given, with the agent's
configuration in place (`shotgun --agent claude <repo> sh` is a shell in
which `claude` is signed in). Git mode works the same way. The summary shows
`agent: <name> (--agent)`, what is forwarded and the agent's home.

**Only the chosen agent's files go over, read-only.** Choosing Claude Code
forwards none of pi's configuration, and the other way round. Each agent's
list is the vetted one in `lib/shotgun/harness.rb`:

- **Claude Code:** `~/.claude/.credentials.json`, `~/.claude/settings.json`
  (a filtered copy, see below), `~/.claude/CLAUDE.md`, and the entries of `~/.claude/skills`,
  `~/.claude/agents`, `~/.claude/commands`.
- **Codex:** `~/.codex/auth.json`, `~/.codex/config.toml`,
  `~/.codex/AGENTS.md`.

Never forwarded: transcripts, history, sessions, logs, caches, plugins, hook
scripts, and Claude Code's account file `~/.claude.json` (every project's
history and its MCP servers' secrets). `~/.claude`, `~/.claude.json` and
`~/.codex` are protected paths, like `~/.pi`: no `.pi-sandbox` path can
mount them, and a forwarded symlink that resolves into one refuses the
launch.

**Claude Code's `settings.json` goes over filtered.** Claude applies that
file's `env` to itself and to everything it runs, so an operator's token in it
would act inside the sandbox. The sandbox gets a read-only copy, made for the
session and removed with it, without:

- every `env` variable except the model and endpoint ones:
  `ANTHROPIC_BASE_URL`, `ANTHROPIC_MODEL`, `ANTHROPIC_SMALL_FAST_MODEL`,
  `ANTHROPIC_DEFAULT_{FABLE,OPUS,SONNET,HAIKU}_MODEL`,
  `CLAUDE_CODE_SUBAGENT_MODEL`, `CLAUDE_CODE_EFFORT_LEVEL`,
  `CLAUDE_CODE_MAX_OUTPUT_TOKENS`, `MAX_THINKING_TOKENS`, `API_TIMEOUT_MS`,
  `BASH_DEFAULT_TIMEOUT_MS` and `BASH_MAX_TIMEOUT_MS`. One whose value is a
  URL with a user name or password in it is dropped too;
- the commands that print credentials: `apiKeyHelper`, `proxyAuthHelper`,
  `otelHeadersHelper`, `headersHelper`, `policyHelper`, `awsAuthRefresh`,
  `awsCredentialExport`, `gcpAuthRefresh`, and any other top-level key named
  like one.

The summary names the keys left out, never their values (`not forwarded from
~/.claude/settings.json: apiKeyHelper, env.MY_TOKEN`). A file that isn't a
JSON object isn't forwarded at all, and the summary says so. Your own file is
never changed. If you sign Claude in through that file (`ANTHROPIC_API_KEY`,
`ANTHROPIC_AUTH_TOKEN`, `apiKeyHelper`, a cloud provider's variables), the
sandboxed Claude is not signed in that way; sign in on the host with `claude`
(`/login`), whose `.credentials.json` is forwarded.

**A session-only home.** Claude Code and Codex write to their config
directories constantly, so each gets a fresh, empty, writable directory
(`/home/dev/.claude`, `/home/dev/.codex`) that is private to the session and
**discarded when it ends** (a tmpfs owned by the sandbox user; nothing of it
is on the host).
The read-only files sit inside it; writing to them fails (`Read-only file
system`). Nothing carries over between launches: no resuming an earlier
conversation. Shotgun seeds a minimal account file there so Claude Code
starts without its onboarding screens and without the "trust this folder?"
dialog for `/workspace`; **its permission prompts are untouched**. Pass its
own flags (`--permission-mode`, `--allowedTools`, …) in the command when an
unattended run needs fewer prompts. Its auto-updater, telemetry and the
claude.ai connectors (the account's mail, calendar and drives) are switched
off in the sandbox.

Codex's credentials are bound read-only in its home like Claude Code's.
Its `config.toml` is bound read-only beside it and **copied** into the home
at start, with `[projects."/workspace"] trust_level = "trusted"` appended
unless your config already names `/workspace`: Codex saves its trust
decision in that file, and the copy lives only as long as the session.
Codex's own approval policy and sandbox mode are untouched; `codex exec`
runs read-only unless you pass `--sandbox workspace-write` (its sandbox
works inside shotgun's).

**Installing.** The default image ships pinned Claude Code
(`@anthropic-ai/claude-code`) and Codex (`@openai/codex`) next to pi. A
repo's own `image` or `containerfile` must install whichever agent it uses;
on an Alpine-based recipe (like the one `shotgun scaffold` writes):

```dockerfile
RUN apk add --no-cache libgcc libstdc++ bubblewrap
RUN npm install -g --ignore-scripts @anthropic-ai/claude-code@2.1.337 @openai/codex@0.174.0 \
 && node /usr/local/lib/node_modules/@anthropic-ai/claude-code/install.cjs \
 && npm cache clean --force
```

Claude Code's package places its native binary in a postinstall script,
which `--ignore-scripts` skips, hence the explicit `install.cjs`. The two
agents add about 800 MB to the image.

**Missing agent.** Every agent but pi runs behind a small check: if the
image has no `claude` (or `codex`) on `PATH`, the sandbox prints
`shotgun: the claude agent needs claude on PATH and this image has none; …`
and exits 127 before anything else runs. The check happens in the sandbox,
not before it starts: shotgun never probes a named image.

**Limits.**

- **A read-only token can't be refreshed and saved by the agent.** The
  forwarded access token is used until it expires. Then the agent tries to
  refresh it: it may hold the new token in memory for the rest of the
  session, or fail and ask you to sign in, which you can't do usefully in
  the sandbox. With a provider that rotates refresh tokens, a refresh inside
  the sandbox can also leave the host's copy unusable, signing the host's
  agent out. Before a long unattended run, start the agent on the host once
  so its token is fresh. A proxy that holds the key outside the sandbox is
  the later option; it is not built.
- **The forwarded credential is readable by everything in the sandbox.**
  Whatever the agent runs can read it and send it to any host it can reach;
  the egress allowlist bounds where, not what. Claude Code's credentials
  file also holds your MCP servers' sign-ins; it goes over whole or not at
  all.
- The filter knows `env` and credential commands. A secret written anywhere
  else in Claude Code's `settings.json` (an HTTP hook's `headers`, a plugin's
  options, a token in a URL's path or query) still goes over, and so does
  everything in a repo's committed `.claude/settings.json`.
- Hooks, status lines and plugins named in a forwarded `settings.json` point
  at host files that aren't in the sandbox; they fail there.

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

**Weaker than `repo`:** this profile runs without `--cap-drop=all` and
`no-new-privileges`. The nested engine maps its user ids through
`newuidmap` and `newgidmap`, which are setuid root, and either flag makes
every nested podman call fail. So a setuid-root program in the image can make
the agent root *inside the sandbox container* (on the host that root is an
unprivileged subordinate uid, with fewer rights than you have). The default
image therefore carries no other setuid or setgid program, and root's
password is locked; an image of your own may carry more, and shotgun doesn't
check.

## `gui`

`repo` plus a Wayland socket passthrough. **A Wayland socket is a hole (input,
clipboard, surfaces). The guarantee is: cannot see other repos — not: cannot
pester the compositor.** This profile is weaker by design and documented as
such; brokered compositor isolation is out of scope.

Like `repo`, it runs with no capabilities and `no-new-privileges`.

Optional X11 fallback (`allow_x11`) mounts `/tmp/.X11-unix` read-only when a
client app needs it.

## `gui-compose`

GUI client plus compose dependencies. Both of the above — Wayland socket and
nested engine. The heavy profile; never the default. Like `compose`, it runs
without `--cap-drop=all` and `no-new-privileges`: the nested engine needs its
setuid id-mapping tools.

## Overrides and approval

A repo can commit a `./.pi-sandbox` file to pin a profile or whitelist extra
paths:

```toml
profile = "compose"
paths = ["tmp/", "~/.bundle"]
```

`.pi-sandbox` sits in the writable `/workspace`, so the agent can edit it. Any
request beyond the auto-detected default (a pinned profile that differs from
detection, unless the host's `--profile` decides the profile, or a `~/...` path, which mounts read/write) needs your approval
before launch, as does an `unmask` pattern (see [Secret files in the
repo](#secret-files-in-the-repo)) and, under `--egress`, an `[egress]` host
beyond the built-in list (see [Network egress](#network-egress)), an
`agent` other than pi without `--agent` (see [Agents](#agents)), and
`signing = true` (see [Signed agent commits](#signed-agent-commits)), which
the prompt shows as `signing: hands the agent signing key to the session
(readable inside it); commits signed as the agent identity`. The approval
covers handing over the key, not one particular key: rotating it does not
ask again. `signing = true` needs git mode (`git = true` or the host's
`--git`); without either the `.pi-sandbox` is refused. `--git` never
approves signing. Shotgun prints the exact request and asks `[y/N]`. A yes is
saved in `~/.config/shotgun/approvals.json`, keyed by the repo and the exact
request (resolved profile plus each path and where it resolves), so the next
launch doesn't ask. If anything in the request changes, including the detected
profile under it, shotgun asks again. With no terminal to ask on, it refuses to
launch. `shotgun --yolo <repo>` (or `shotgun run --yolo <repo>`) approves
without asking and saves nothing. The approval store is a protected path: no
whitelist or repo may reach `~/.config/shotgun`. The same goes for
`~/.config/herdr`, `~/.local/state/herdr` and `~/.local/state/shotgun`. Other tools' state (a
supervisor's keys, sockets or run state under `~/.config` or
`~/.local/state`) is not refused by name, but it is never mounted unless a
`.pi-sandbox` path asks for it and you approve, and a headless launch never
approves.

`backend` is not a `.pi-sandbox` key, and there is no other way for a repo
to choose its backend: a `.pi-sandbox` that names one is refused like any
unknown key. Which backend runs a sandbox is the host's choice
(`--backend`), because a backend that keeps fewer guarantees is a weaker
sandbox. See [Backends and their guarantees](#backends-and-their-guarantees).

### Headless launches

`shotgun --headless <repo>` (or `shotgun run --headless <repo>`) is for a
script, CI job or supervisor with nobody at the terminal. It never asks, even
if a terminal is attached, and never defaults to yes:

- A launch whose `.pi-sandbox` request is not already saved in
  `~/.config/shotgun/approvals.json`, or whose detected profile widened since
  the last launch, aborts before anything is built or started. It prints the
  request, then one JSON line on stderr, and exits **75** (distinct from 2,
  usage/refusal, and 3, launch failure):
  `{"headless":"approval_required","reason":"request_not_approved"|"profile_change_not_approved","repo":"…","requests":["…"],"exit_code":75}`.
- Only requests already recorded by an earlier interactive yes proceed, and
  exactly as recorded: a headless launch saves no approval and records no
  widened profile. A first launch or a narrowing change is still recorded
  silently, since it grants nothing.
- `--yolo` with `--headless` is rejected (exit 2). No flag, environment
  variable or file an unattended caller can supply widens the sandbox:
  widening stays a `[y/N]` on the host.
- `--agent <name>` is the host's choice of agent and combines with
  `--headless`; a repo's own `agent` key needs an earlier interactive yes
  (see [Agents](#agents)).
- `--egress` only narrows, so it combines with `--headless`
  (`shotgun --headless --egress <repo>`); hosts the repo's `.pi-sandbox`
  adds beyond it need an earlier interactive yes (see [Network
  egress](#network-egress)).
- A repo with `signing = true` whose agent key is missing or expired is
  refused (exit 2) before anything is asked or started, with one JSON line
  on stderr: `{"headless":"refused","reason":"signing_key_missing"|"signing_key_expired"|"signing_key_changed"|"signing_key_malformed","repo":"…",…,"exit_code":2}`
  (an expired key adds `"expires"`). The key is checked again just before
  it is handed to the session: one removed since the launch was planned is
  `signing_key_missing`, one replaced by a different key is
  `signing_key_changed` (launch again to use the current key), one that
  expired meanwhile is `signing_key_expired`, and one whose record
  became unreadable is `signing_key_malformed`; nothing
  runs and no key copy is made. It is never 75: no approval can create
  a key, so a supervisor must not ask for one and retry. With `--events`,
  its `exit` event carries the same `refusal` reason. See [Signed agent
  commits](#signed-agent-commits).
- `--allow-profiles <p,…>` refuses the launch (exit 2) unless the
  resolved profile, detected or pinned by `.pi-sandbox`, is one of those
  listed. It only restricts: repeating it intersects the lists, and nothing
  else changes. A marker file the agent adds (a `compose.yml`, a `.desktop`
  file) or a `profile` pin can't take an unattended launch to `compose` or
  `gui` past it. For unattended agents, pass `--headless --allow-profiles
  repo` (or `repo,compose` if the repo needs nested containers); without it
  a headless launch resolves any profile, as before. The refusal comes
  before any prompt, build, record or container; with `--events`, its `exit`
  event carries `refusal: "profile_not_allowed"`, `profile` and
  `allowed_profiles`. It is checked against the final profile, so it also
  covers a `--profile` pin.
- `--allow-backends <b,…>` does the same for the sandbox backend: the
  launch is refused (exit 2) before any prompt, build, record or container
  unless its backend (`--backend`, default podman) is one of those listed.
  It only restricts, repeating it intersects, and it works with
  `--headless`. With `--events`, its `exit` event carries `refusal:
  "backend_not_allowed"`, `backend` and `allowed_backends`. Podman is the
  only backend today, so the flag matters once weaker backends exist: a
  workflow runner passes `--allow-backends podman` to keep unattended work
  on it.
- `--git` turns git mode on (see [`repo` with `git = true`](#repo-with-git--true)).
  It only narrows, so it needs no approval and combines with `--headless`.
- `--profile <name>` pins the profile, and `--profile` only narrows: the
  named profile may not gain a grant the **detected** profile lacks (the
  nested engine or the Wayland socket). So `compose` and `gui` may drop to
  `repo`, `gui-compose` to `gui`, `compose` or `repo`, and any profile may
  name itself; `repo` to anything, or `compose` to `gui` and back, is
  refused (exit 2, `refusal: "profile_widening"`, `profile` and
  `detected_profile` on the `exit` event), never approved. It wins over a
  `.pi-sandbox` `profile` pin, which then asks for nothing; a pin wider than
  detection stays out of the flag's reach, because widening is a
  `.pi-sandbox` pin plus your yes. A narrowing it causes is not recorded as
  the repo's launched profile (see [Detected profile
  changes](#detected-profile-changes)).
- A supervisor that runs each job in a fresh linked worktree has a new path
  every time, and approvals are per path. When `--git` and `--profile`
  cover everything the worktree's `.pi-sandbox` asks for (`git = true`, a
  narrowing `profile` pin), the headless launch needs no approval. Anything
  else it asks for (`~/` paths, `unmask`, egress hosts beyond `--egress`, an
  `agent` without `--agent`, a `containerfile`, `signing = true`)
  still needs an earlier yes for that path, so it exits 75. An approval saved at a wider profile still
  covers the same request at the narrower profile `--profile` picks. The
  summary shows `profile: repo (--profile; detected: compose)` and `git
  mode: on (--git)`; the session record and the `launch` event carry
  `detected_profile`, `profile_source` and `git_source`.

### Supervising sessions

Every launch is a session with an id (`--session-id <id>`, or generated),
recorded under `~/.config/shotgun/sessions/`, a protected path no sandbox can
reach, and carried as the container's `shotgun.session` label. `--events
<path>` writes JSON lines about the launch to a file the host names (refused
inside the repo, where the agent could forge them); `shotgun sessions` lists
sessions and `shotgun stop|kill <id>` ends one. These only observe or end a
session: none of them widens what a sandbox can reach, and the sandbox has no
way to call them (no Shotgun store, no podman socket). See the README's
Supervising Sessions for the event fields and exit statuses.
`shotgun clean` (and `deliver --clean`) only remove what ended sessions
left; they never touch a running or starting session, and a supervisor's
`--yes` never covers undelivered work.

### Agent state reports

When someone listens (`--events`, or a launch from a herdr pane), the
sandbox gets one more thing: a
write-only channel for saying what the agent is doing. It is this session's
own directory, `~/.local/state/shotgun/agent-state/<id>/`, mounted
read-only at `/opt/shotgun/state`, holding a FIFO (`report`) and a reporter
(`sh /opt/shotgun/state/shotgun-state working|blocked|idle`, also named by
`$SHOTGUN_STATE`). What crosses it is one word per line, and only three
words: `working`, `blocked` (waiting for the user) and `idle`. The launcher
on the host drops anything else, drops lines over 16 bytes, and forwards at
most one change every 0.2 s (a burst collapses to its latest state), as
`state` events and, from a herdr pane, as herdr's `pane.report_agent` for
the launching pane (`HERDR_PANE_ID`), followed by `pane.release_agent` when
the session ends. The launcher talks to herdr from the host; herdr's control
socket, its directories and the `HERDR_*` variables never enter the sandbox
(whoever holds that socket can type into any pane). The channel has no read path and no addressing: nothing
flows back into the sandbox, it can't name another session, and it can't
create, replace or remove anything in that directory. Other sessions'
directories are a protected path (`~/.local/state/shotgun`), so no
`.pi-sandbox` entry reaches them. Without a listener there is no mount and
no reader. The directory is removed when the session ends, and refused
outright if it would hold herdr's socket.

The built-in agents report through it by themselves, wired from files in
that directory, never from the host's hook configuration:

- **Claude Code:** `claude` gets `--settings
  /opt/shotgun/state/claude-settings.json`, an extra settings layer merged
  with yours: a prompt or tool use reports `working`, a permission or
  question dialog `blocked`, a finished or failed turn and a new session
  `idle`. Only when the command starts with `claude`.
- **Codex:** its setup copies the same hooks into the session-only
  `~/.codex/hooks.json` (the host's `hooks.json` is never forwarded) and adds
  Codex's trust records for exactly those hooks to the session's config
  copy, so they run without a review prompt. The records are recorded from
  the image's pinned Codex (`bin/record-codex-hook-trust`); a different
  Codex in a custom image may ask to review them or skip them.
- **pi:** `pi` gets `-e /opt/shotgun/state/pi-state.ts`, a small extension:
  a new session reports `idle`, a run `working` until pi settles, and
  `blocked` while another extension holds pi's in-process `herdr:blocked`
  event (pi itself has no approval prompts). With no command in a custom
  image, whose default command is unknown, pi reports nothing.

Any other command reports only what it writes itself (`sh "$SHOTGUN_STATE"
working`). Without a listener, every agent launches exactly as before.

Shotgun's own wait for a person counts too: while its y/N approval prompt
is up, the stream gets a `blocked` state with `source: "shotgun"` and a
herdr pane shows `blocked` until the answer; a headless launch that needs
approval writes the same `blocked` state just before exiting 75. A report
is only as true as the agent making it: a compromised agent can claim to be
idle, never anything more, and agents that don't report keep herdr's
screen-based detection.

### Detected profile changes

Detection reads files in the writable `/workspace` too, so the agent can
widen its next launch without touching `.pi-sandbox`: adding a `compose.yml`
moves `repo` to `compose` (nested engine, seccomp unconfined), and a GUI
marker such as a `gtk` dependency in `Cargo.toml` moves it to `gui` (the
Wayland socket). Shotgun therefore records, in the same
`~/.config/shotgun/approvals.json`, the profile each repo last launched
with (a `launched_profile` key in the repo's entry, next to any approval),
and compares the resolved profile against it on every launch:

- **First launch of a repo:** the profile is recorded without asking.
- **Same profile:** nothing happens.
- **Wider profile** (one that gains a grant: the nested engine or the
  Wayland socket — so `repo` to anything else, `compose` or `gui` to
  `gui-compose`, and `compose` to `gui` or back, since each has something
  the other lacks): shotgun shows the change (`profile: repo → compose`)
  and the repo files that triggered detection (`detected from:
  compose.yml`), and asks `[y/N]`. A yes records the new profile; anything
  else refuses to launch (exit 2). With no terminal it refuses; `--yolo`
  launches without asking and records nothing.
- **Narrower profile:** recorded without asking, except a narrowing a
  host's `--profile` causes: that is the launch's choice, not the repo's
  new baseline, so nothing is recorded and a later plain launch isn't asked
  about widening back. A widening against the recorded profile still asks
  under `--profile`.

When `.pi-sandbox` also has a request to approve, a widening change is shown
inside that one request prompt (`profile since the last launch: repo →
compose`), not as a second prompt. An already-approved request covers the
profile it resolves to, because the approval names that profile: launching
under it records the profile without asking again. An approval entry saved
before launch profiles were recorded uses its approved profile as the last
launched one, and the approval itself stays valid.

## Backends and their guarantees

A backend is the engine that builds the sandbox. Each one states which of
Shotgun's guarantees it keeps, and Shotgun refuses a launch that needs a
guarantee the chosen backend lacks: the launch is **refused, never
downgraded**. The refusal comes before any prompt, build, record or
container, exits 2, and names the first missing guarantee, for example
`profile compose needs a nested container engine, which backend <name> does
not provide`. With `--events`, the `exit` event carries `refusal:
"backend_lacks_guarantee"`, `backend`, `guarantee` (the first missing one)
and `missing` (all of them).

`shotgun backends` lists this host's backends, whether each runs here (with
its version, or why not), and what each keeps:

```
$ shotgun backends
podman   available   rootless 6.1
  keeps: repo-only writes, read-only host repo (git mode), secret masking,
         egress allowlist, resource limits, uid remap, image contract,
         nested engine (compose), gui socket, no host env,
         process/network/keyring isolation, signing key delivery
```

| Guarantee | What it promises | Required when | Podman |
|---|---|---|---|
| repo-only writes | nothing on the host is writable but the repo (in git mode, the session's private clone), Shotgun's own volumes and paths you approved | every launch | kept |
| read-only host repo (git mode) | the checkout is visible read-only at `/host` and the agent works in a private clone | git mode is on | kept |
| secret masking | masked secret files read as empty and can't be written | a secret file is masked | kept |
| egress allowlist | the sandbox reaches the network only through the allowlist proxy | egress is on (`--egress` or `[egress]`) | kept |
| resource limits | memory, CPU and process limits hold on the whole sandbox | a host limit flag or a `[limits]` table sets them (the defaults alone don't require it) | kept |
| uid remap | the sandbox's users map onto the host user and its subordinate ids, never host root; the nested engine's own uid mapping depends on it | the profile is `compose` or `gui-compose` | kept |
| image contract | the sandbox runs a named or built image that passes the [image contract](#the-image-contract) | `.pi-sandbox` names `image` or `containerfile` | kept |
| nested engine (compose) | the sandbox has its own container engine for compose services | the profile is `compose` or `gui-compose` | kept |
| gui socket | only the Wayland socket is shared, as described under [`gui`](#gui) | the profile is `gui` or `gui-compose` | kept |
| no host env | the sandbox starts from an empty environment plus what Shotgun sets | every launch | kept |
| process/network/keyring isolation | no reach into the host's processes, network namespace or kernel keyring | every launch | kept |
| signing key delivery | the agent signing key arrives only as a transient read-only copy, never as a host path | `signing = true` | kept |

The Podman column is Podman's promise, not Shotgun's in general: every
section above describes how rootless Podman keeps these. A new backend adds
its own column, filled in honestly, and any guarantee it can't keep becomes
a refusal for the launches that need it.

The backend is the host's choice. `--backend <name>` picks it (default
`podman`, the only one accepted today; anything else is refused with exit
2: `unknown backend "bwrap" (available: podman)`), and `--allow-backends`
restricts which ones a launch may use (see [Supervising
sessions](#supervising-sessions)). `.pi-sandbox` can never choose a
backend. If the chosen backend can't run on this host, the launch fails
before any prompt, build or record (`backend podman is not available:
podman is not installed`). Every session records its backend; `stop`,
`kill`, `deliver` and `clean` act on a session only through the backend
that started it, and refuse a session whose backend isn't available here.
