# Bubblewrap spike: probe findings (Q2, Q3, Q4)

Scope: [00-scope.md](00-scope.md) Q2–Q4. Q1 (code seam inventory) is in [findings-q1-seam.md](findings-q1-seam.md). Exploration only; no product code changed.

| | |
|---|---|
| Date | 2026-12-05 |
| Host | Omarchy (Arch), kernel 7.2.15, bubblewrap 0.13.1, podman 6.1.4, pasta (passt) from the distro, git 2.54.0, herdr 0.9.5 |
| Filesystems | `/var/tmp` btrfs (reflink yes), `/tmp` tmpfs (reflink no) |
| Probe root | `SPIKE_ROOT=/var/tmp/bwrap-spike-$USER` (outside the repo and `$HOME`) |
| Probe code | [`probe/`](probe/); every transcript quoted here is under [`probe/transcripts/`](probe/transcripts/) |

## How the probes were run

- `probe/setup.sh` makes throwaway repos (`repo`, `compose`, `gui`, `gui-compose`, `git`) and a **fake `$HOME`** under `$SPIKE_ROOT`. The fake home has a fake ssh key, fake aws creds, fake herdr and gh config, a fake `~/.pi/agent/auth.json` and a whitelistable `~/.bundle`.
- `probe/shotgun.sh` runs this worktree's shotgun with `HOME=<fake home>`, so approvals, session records and forwarded agent files never touch the real ones. Podman still uses the real rootless store, which already held `localhost/shotgun-agent`, so nothing was pulled or built.
- `probe/podman-argvs.sh` prints the real `podman run` argv per profile (`SHOTGUN_NO_LAUNCH=1`).
- `probe/bwrap-argv.sh <profile>` is the **hand translation** of that argv, written per profile. It is not a generator. Probe-only flags (`--net share`, `--leak-env`, `--no-seccomp`, `--hostgit-rw`, …) build the naive or widening variants so they can be shown side by side.
- `probe/inside.sh` is one POSIX-sh check script. It ran inside the **real podman sandbox** (real `shotgun --yolo` launch on the probe repo) and inside the bwrap sandbox. `probe/run-q2.sh` runs every profile both ways.
- Cleanup: the podman state and session volumes the real launches created were removed afterwards with `podman volume rm`. The one herdr session dir was removed. No probe processes were left. Probe-created git worktrees and branches exist only in the throwaway repos.

## Q2: can a bwrap argv reproduce the posture without widening it?

**Answer: yes, but not with the naive translation.** The argv the scope sketches (`--unshare-all --share-net`, binds, tmpfs) widens the sandbox in four ways compared with podman. Each one has a flag that closes it, and each fix was probed. With those fixes, every visibility and write check matches podman's (diff below). Some differences remain, and they favour neither side cleanly: no `/sys`, `NoNewPrivs=1`, host uid, host `/usr`.

**Stop-rule call:** the stop-and-write rule is about a host path that podman hides and bwrap cannot. None of the four widenings is a filesystem path, and each closes with a bwrap or pasta flag, so the probe kept going. Each one is a **mandatory rule** for any bwrap argv builder (see "Rules a bwrap argv must follow"). They are pitch Rabbit Holes, not No Gos.

### The final argv (repo profile)

podman's argv for `repos/repo`, from `probe/podman-argvs.sh`:

```
podman run --rm -i --userns=keep-id:uid=65535,gid=65535 -v <repo>:/workspace:z --label shotgun.session=probe-repo
  -v shotgun-repo-5696ed:/home/dev/.pi -v <home>/.bundle:/home/dev/.bundle:z -v <repo>/.git:/workspace/.git:rw
  -v <repo>/.git/hooks:/workspace/.git/hooks:ro -v <repo>/.git/config:/workspace/.git/config:ro
  -v <home>/.pi/agent/auth.json:/home/dev/.pi/agent/auth.json:ro -v <home>/.cache/shotgun/empty:/workspace/.env:ro,z
  -v <home>/.local/state/shotgun/agent-state/probe-repo:/opt/shotgun/state:ro,z -e SHOTGUN_STATE=/opt/shotgun/state/shotgun-state
  --memory 61g --memory-swap 61g --cpus 24 --pids-limit 4096 -w /workspace localhost/shotgun-agent:latest pi -e /opt/shotgun/state/pi-state.ts
```

Its bwrap translation:

```
[systemd-run --user --scope -p MemoryMax=61G -p MemorySwapMax=0 -p CPUQuota=2400% -p TasksMax=4096]   # --limits
pasta --config-net --quiet -T none -U none --map-guest-addr 169.254.1.2 --dns-forward 169.254.1.1 --
bwrap --unshare-all --die-with-parent --share-net --uid 1000 --gid 1000 --seccomp 9 --new-session
  --clearenv --setenv PATH /usr/local/bin:/usr/bin --setenv HOME /home/dev --setenv USER dev --setenv LANG … --setenv TERM …
  --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/bin /sbin --symlink usr/lib /lib --symlink usr/lib /lib64
  --ro-bind /etc/ld.so.cache … --ro-bind /etc/ssl … --ro-bind /etc/ca-certificates … --ro-bind /etc/hosts …
  --ro-bind /etc/nsswitch.conf … --ro-bind /etc/localtime … --ro-bind /etc/protocols … --ro-bind /etc/services …
  --ro-bind <synth>/passwd /etc/passwd --ro-bind <synth>/group /etc/group --ro-bind <synth>/resolv.conf /etc/resolv.conf
  --proc /proc --dev /dev --tmpfs /tmp --tmpfs /run --tmpfs /var --dir /var/tmp --tmpfs /home --dir /home/dev
  --bind <repo> /workspace
  --bind <state dir> /home/dev/.pi                                   # was: named volume shotgun-repo-5696ed
  --bind <home>/.bundle /home/dev/.bundle                             # Paths.mounts, "z" → rw bind
  --bind <repo>/.git /workspace/.git                                  # GitDir.guards, "rw"
  --ro-bind <repo>/.git/hooks /workspace/.git/hooks                   # "ro" → --ro-bind
  --ro-bind <repo>/.git/config /workspace/.git/config
  --ro-bind <home>/.pi/agent/auth.json /home/dev/.pi/agent/auth.json  # Harness forwarding (fake file)
  --ro-bind <home>/.cache/shotgun/empty /workspace/.env               # Mask.args
  --ro-bind <agent-state dir> /opt/shotgun/state --setenv SHOTGUN_STATE /opt/shotgun/state/shotgun-state
  --remount-ro / --chdir /workspace -- <command>
```

fd 9 is the BPF from `probe/seccomp-keyring.py`. `<synth>/passwd` maps the invoking uid to `dev` with home `/home/dev`. The full literal argv for every profile is the `argv:` line at the top of each `probe/transcripts/bwrap-<profile>.txt`. The probe used the repo profile's whitelist and mask; the W4 `/proc` masks are a separate probe (`proc-mask.txt`) and not yet in `bwrap-argv.sh`.

Line by line, the translation is mechanical. `-v h:c:<opts>` becomes `--ro-bind` when the options contain `ro`, otherwise `--bind`, and `z` is dropped. `-e` becomes `--setenv`. `-w` becomes `--chdir`. The image becomes host `/usr`, a selective `/etc` and tmpfs dirs. The named volume becomes a host dir. Labels and `--name` have no equivalent. Bind order matters: a parent bind must come before the binds nested inside it. bwrap creates missing mount points inside rw binds on the host. For example, `<state dir>/agent/auth.json` appeared as an empty file on the host, the same as podman does inside a volume.

### Visibility diff: podman vs bwrap (repo profile)

`diff` of `inside.sh` output, real podman launch (`<`) vs bwrap (`>`), from `transcripts/podman-repo.txt` and `bwrap-repo.txt`. **Every line not in this diff is identical.** That covers all secret and home paths (absent), all host sockets (absent), and all write checks: repo writable; `/usr`, `/etc`, sibling repos and spike root denied; `.git/hooks`, `.git/config`, `auth.json` and `/opt/shotgun/state` denied; `/tmp`, `$HOME`, `~/.pi` and `~/.bundle` writable. It also covers the masked `.env` (empty) and the forwarded fake `auth.json`.

```
< id:  uid=65535(dev) gid=65535(dev) groups=65535(dev)
> id:  uid=1000(dev) gid=1000(dev) groups=1000(dev),65534(nobody)
< env names: HOME HOSTNAME PATH PWD SHLVL SHOTGUN_STATE XDG_RUNTIME_DIR container
> env names: _ HOME LANG PATH PWD SHLVL SHOTGUN_STATE TERM USER
< ls $HOME: .bundle .config .local .pi          (image-provided dirs)
> ls $HOME: .bundle .pi
< read /etc/shadow: denied/absent (exists)      (the image's, mode 0000)
> read /etc/shadow: denied/absent (absent)      (selective /etc: never bound)
< ls /etc: 56 entries                           > ls /etc: 11 entries
< see /run/user/dev: VISIBLE+READABLE           (image's runtime dir, empty)
> see /run/user/dev: absent
< NoNewPrivs: 0                                 > NoNewPrivs: 1   (bwrap is stricter)
< uid_map: 0 1 65535; 65535 0 1; 65536 65536 1; > uid_map: 1000 0 1;
< /dev: … mqueue …                              > (no mqueue)
< /sys visible: yes (ro)                        > /sys visible: no
```

Secrets that must be absent, verbatim from `bwrap-repo.txt` (podman's are the same):

```
see /home/kjlape/.ssh:                                     absent
see /home/kjlape/.aws:                                     absent
see /home/kjlape/.config/herdr:                            absent
see /home/kjlape/.config/gh:                               absent
see /home/kjlape/.local/share/containers:                  absent
see /home/kjlape/.claude:                                  absent
see /var/tmp/bwrap-spike-kjlape/home/.ssh/id_ed25519:      absent
see /var/tmp/bwrap-spike-kjlape/home/.aws/credentials:     absent
see /var/tmp/bwrap-spike-kjlape/home/.config/herdr/config.toml: absent
see /var/tmp/bwrap-spike-kjlape/repos:                     absent
read /etc/shadow:                                          denied/absent (absent)
see /run/user/1000/podman/podman.sock:                     absent
see /run/user/1000/bus:                                    absent
see /run/user/1000/wayland-1:                              absent
see /var/run/docker.sock:                                  absent
write /var/tmp/bwrap-spike-kjlape/repos/.probe-outside:    denied
write /workspace/.git/hooks/.probe-hook:                   denied
cat /workspace/.env (masked):                              []
```

Git mode (`podman-git.txt` vs `bwrap-git.txt`) gives identical `/host` results: `write /host/.probe-host`, `/host/.git/.probe-host-git` and `/host/README.md` are all `denied` in both. `.git/hooks` and `config` are writable in both, because in git mode they belong to the private clone.

Extra mounts from `.pi-sandbox` keep exactly the ro/rw split that `Paths` and `GitDir` vetted: `~/.bundle` (`z` in podman, so rw) is rw, and hooks and config (`ro`) are read-only, as shown above. Invalid whitelists are refused before any argv exists, whichever backend would consume it (`refusals.txt`): `~/.ssh`, `~/.config` (reaches `~/.config/gh`) and `~/.local/state/shotgun` are refused as protected. `/run/user/1000` is refused as absolute, `../git` as escaping the repo, and `~/projects` as not a dot-dir. All exit 2.

### The four widenings in the naive translation (and the probed fixes)

| # | Naive argv | What leaks (transcript) | podman | Fix (probed) |
|---|---|---|---|---|
| W1 | `--share-net` on the host netns | 37 host **abstract unix sockets** visible. Host **loopback-only** services reachable: `127.0.0.1:18080`, `127.0.0.1:1065` (`network.txt`, `bwrap-repo-sharenet.txt`) | 0 abstract sockets. Loopback unreachable. Only `0.0.0.0` ports reachable, via `host.containers.internal` | `pasta --config-net -T none -U none --map-guest-addr 169.254.1.2 --dns-forward 169.254.1.1` plus a synthetic `resolv.conf`. Result: 0 abstract sockets, loopback unreachable, `169.254.1.2:22` reachable, DNS ok. Plain `pasta --config-net` is NOT enough: its default `-T auto` forwards host loopback ports in. |
| W2 | no `--clearenv` | 122 host env vars reach the sandbox, 22 named `*TOKEN*`/`*KEY*`/`*SECRET*`, plus `DBUS_SESSION_BUS_ADDRESS` and `XDG_RUNTIME_DIR` (`bwrap-repo-leakenv.txt`, counts only) | 8 vars, none from the host | `--clearenv` plus explicit `--setenv` |
| W3 | no seccomp (bwrap applies none) | The sandbox **reads the launching shell's session keyring**: `read host session key -> b'FAKE-SESSION-SECRET'`. `add_key` works (it lands in the sandbox userns's own `_uid.1000` keyring, not the host `@u`, and is visible in host `/proc/keys` while alive) (`keyring.txt`) | Fresh session keyring (`Required key not available`). `add_key` gets `ENOSYS` | `--seccomp 9` with a BPF that returns `ENOSYS` for `add_key`, `request_key` and `keyctl` (`seccomp-keyring.py`). Result: `search @s -> Function not implemented`. One seccomp probe as the scope allows; full podman-parity profile is follow-up. |
| W4 | `--proc /proc` unmasked | `/proc/keys` shows the host's 10 keyring descriptions. `/proc/timer_list` is readable | `/proc/keys` 0 lines | `--ro-bind /dev/null /proc/keys` (and `timer_list`) after `--proc`. Result: `Permission denied` (`proc-mask.txt`) |

Also fixed in the argv, though not a host-visibility widening: bwrap's root is its own tmpfs, so `/etc/.probe-write` succeeded (in the sandbox's tmpfs only). `--remount-ro /` makes it `denied`, matching podman. Under pasta, bwrap ran as `uid=0` (pasta's userns maps the host uid to 0). `--uid $(id -u) --gid $(id -g)` maps it back.

### Rules a bwrap argv must follow

These should become the bwrap pitch's Rabbit Holes:

1. Never share the host network namespace. Use pasta with `-T none -U none` (W1).
2. Always `--clearenv` (W2).
3. Always install a seccomp filter that at least denies the keyring syscalls, ideally podman-default parity (W3).
4. Mask `/proc/keys` and `/proc/timer_list` (W4).
5. Use `--remount-ro /`.
6. Every host dir the backend invents must live under a `Paths::PROTECTED_DIRS` root, or the next sandbox's `.pi-sandbox` could whitelist it (`~/.local/share/shotgun/…` is NOT protected today). This covers the state dir that replaces the named volume, session trees and generated `/etc` files. This is the AGENTS.md hard rule applied to the new backend.

## Q3: the gaps podman covers that bwrap doesn't

### Q3.1 compose and gui

**gui: works and keeps the guarantee.** The only vetted socket is bound: `--dir /run/user/dev --chmod 0700 /run/user/dev --bind $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY /run/user/dev/wayland-1 --setenv WAYLAND_DISPLAY wayland-1 --setenv XDG_RUNTIME_DIR /run/user/dev`. This is the same source path `GUILaunch.gui_args` derives, so no `Paths` change is needed. In `bwrap-gui.txt`, `/run/user/dev/wayland-1` is `VISIBLE+READABLE` and `/run/user/1000/{wayland-1,bus,podman/podman.sock}` are `absent`, the same as `podman-gui.txt`. A real Wayland round trip (`bwrap-gui-wayland.txt`): `wayland connected; registry globals received: True 3404 bytes`. X11 (`allow_x11`) was not probed separately. The X11 abstract socket is only reachable on the host netns, which W1's fix removes.

**compose: the mounts translate; the nested engine only works degraded.** `--device /dev/fuse --device /dev/net/tun` becomes `--dev-bind /dev/fuse /dev/fuse --dir /dev/net --dev-bind /dev/net/tun /dev/net/tun`. `DOCKER_HOST` becomes `--setenv`. No host socket is bound (`bwrap-compose.txt`: `/run/user/1000/podman/podman.sock absent`). But the nested engine:

```
# compose argv as podman's (no /sys):                      bwrap-compose-nested.txt
uid_map: 1000 0 1            grep: /etc/subuid: No such file or directory
level=fatal msg="Error determining cgroups mode"
# + probe-only --ro-bind /sys /sys, single-uid storage, no cgroups:   bwrap-compose-nested-sys.txt
$ podman --storage-driver vfs --storage-opt ignore_chown_errors=true --cgroup-manager cgroupfs \
    run --rm --cgroups=disabled --network none docker.io/library/busybox echo nested-ok
nested-ok
```

Podman's compose profile relies on `--uidmap` ranges (65534 subuids) so that the nested engine can map image uids. Unprivileged bwrap can map only the caller's uid, and `NoNewPrivs=1` stops the setuid `newuidmap` inside. So the nested engine must run in **single-uid mode**: `ignore_chown_errors`, the vfs driver (full copies in the tmpfs home, so in RAM), no nested cgroups, and a ro `/sys` bind (podman also gives its sandbox one). Not probed: the nested `podman system service` behind `DOCKER_HOST` (the image starts it; bwrap has nothing to start it), nested networking (pasta in pasta), and `compose up`. **Verdict: no "nested engine (compose)" guarantee on bwrap.** The blocking guarantee is UID mapping for nested containers. Refuse, or document a degraded mode (open question).

### Q3.2 UID/GID

As assumed, the sandbox runs as the invoking uid (`uid=1000(dev)` via a synthetic `/etc/passwd`). Files the agent writes are host-owned (`answer.js` in the session tree is `kjlape kjlape`). The end result is the same as keep-id's, but without the subuid indirection, which is why `Deliver` needs `podman unshare` today; with bwrap it needs no wrap (`[]`). The `/home/dev` convention survives as `--tmpfs /home --dir /home/dev --setenv HOME /home/dev` plus the synthetic passwd entry. It does not have to become an adapter-set `$HOME`, but the adapter must generate `passwd`/`group`. `--uid 65535` would reproduce the number cosmetically (non-goal). Git identity survives: `Session.setup_command`'s `git config user.name/email` moves host-side into the materializer (`identity: Spike Probe <spike@example.invalid>`, from the fake home's git config; a value, never a mount).

### Q3.3 Session state in git mode (worktree + reflink seeding)

**The decided mechanism, a git worktree of the host repo, cannot keep "read-only host repo in git mode".** A linked worktree's `.git` is a file pointing into `<host repo>/.git/worktrees/<id>`. The index and HEAD live there, and objects and refs live in the host's common dir. `transcripts/git-linked.txt`, same seeded worktree, three variants:

```
reflink: yes (btrfs)
seeded: reflink clone of every top-level entry (ignored paths included)
verify: path lists match the parent
cat sessions/lnk1/.git: gitdir: /var/tmp/bwrap-spike-kjlape/repos/git/.git/worktrees/lnk1
=== variant A (host repo only at /host, ro — today's git-mode mounts)
fatal: gitfile does not point to a valid repository: /workspace/.git
=== variant A --hostgit (host repo also ro at its own path)
fatal: Unable to create '/var/tmp/bwrap-spike-kjlape/repos/git/.git/worktrees/lnk1/index.lock': Read-only file system
=== variant A --hostgit-rw (host repo rw at its own path — the WIDENING)
ac1e33b agent change
WROTE /var/tmp/bwrap-spike-kjlape/repos/git/.git/config
MOVED host main to agent commit
```

The only way to commit from a linked worktree of the host repo is to make the host `.git` writable. Then the agent can move any host branch (it moved `main`) and write host git config, which lets it plant `core.fsmonitor` or similar for host git to run. **That is a widening, and a No Go.** (The throwaway repo was restored afterwards: `main` reset, the probe line removed, `git worktree remove`, branch deleted.)

**What keeps the guarantee: seed a session-private git dir instead.** Two layouts were probed, both using the pi-cowboy seeding (reflink probe, then reflink clone of every top-level entry, `git reset -q` mixed, then path-list verify):

- **`clone`**: `<session>/.git` is a private `git clone --no-checkout --no-hardlinks` (origin removed), and the session dir is the work tree. Not a git worktree. **Full round trip passes with today's Deliver code unchanged** except three podman calls.
- **`private`**: `<session>/.git` is a private bare clone, and `<session>/tree` is a linked worktree of that private repo on `shotgun/<id>`. The in-sandbox commit works (the private git dir is bound rw at its own path). **`shotgun deliver` refuses it safely**: it holds the session back as dirty because `WorkspaceStatus` sees `tree/` as untracked. `Deliver.check_clone(<session>/tree)` refuses with `.git is not a directory; refusing to fetch from it`. Supporting it means teaching Deliver, `check_clone` and `WorkspaceStatus` about worktree git dirs. They refuse `.git` files and `commondir` by design, so that is product work with security review.

**Round trip** (`transcripts/roundtrip-clone.txt`): a real git-mode session record, seeded tree, in-sandbox commit, real `shotgun deliver`, and the branch on the main checkout.

```
$ SHOTGUN_NO_LAUNCH=1 shotgun.sh --yolo --session-id rt1 repos/git
record: volume=shotgun-git-c04184-rt1 branch=shotgun/rt1 base=c1e9ea4b9571
$ materialize.sh clone repos/git rt1 sessions/rt1
reflink: yes (btrfs)
seeded: reflink clone of every top-level entry (ignored paths included)
verify: path lists match the parent
## shotgun/rt1
$ bwrap-argv.sh git --workspace sessions/rt1 -- <agent script>
in sandbox: dev at /workspace, HOME=/home/dev
## shotgun/rt1
node_modules seeded: leftpad
identity: Spike Probe <spike@example.invalid>
cannot write /host/README.md
cannot write /host/.git/config
cannot write /host/.git/refs/heads/main
6538916 agent: add answer.js
c1e9ea4 initial commit
$ shotgun deliver repos/git   # real CLI path, podman touchpoints swapped (deliver-driver.rb)
spike: mountpoint(shotgun-git-c04184-rt1) -> /var/tmp/bwrap-spike-kjlape/sessions/rt1
→ delivering agent work from 1 completed session:
    shotgun/rt1  1 commit  "agent: add answer.js"
  delivered 1 branch to /var/tmp/bwrap-spike-kjlape/repos/git
exit 0
$ git -C repos/git branch -v
* main        c1e9ea4 initial commit
  shotgun/rt1 6538916 agent: add answer.js
```

`deliver-driver.rb` runs the real `exe/shotgun deliver` and swaps exactly three podman touchpoints in memory: `Deliver.mountpoint` becomes the session dir, `Deliver::UNSHARE` becomes `[]`, and `Session.running_ids` becomes `[]`. `check_clone`, `WorkspaceStatus`, the fetch with `transfer.fsckObjects` and `create_branches` ran unmodified.

Pattern questions from the scope:

- **Reflink:** yes on btrfs (`/var/tmp`, `/home`), no on tmpfs. The fallback (`materialize-fallback-tmpfs.txt`) checks out HEAD with tracked files only; ignored `node_modules/` is not seeded and verify reports it as an expected mismatch. A product version must tell that apart from a real mismatch.
- **Checked-out branch vs detached HEAD:** the private layouts check out `shotgun/<id>` (clone `HEAD` → `refs/heads/shotgun/<id>`), as `Session.setup_command` does today. `Deliver.create_branches` fetches `HEAD`, so this works with no change.
- **`shotgun clean`:** with `clone` it collapses to `rm -rf <session dir>`, not `git worktree remove` (no registration). With `private` it is `rm -rf` too. `git worktree remove` only applies to the ruled-out layout.
- **Objects cost:** `--no-hardlinks` copies every object. Hardlinks are unsafe: a same-uid agent can chmod and rewrite the host's own inode. A reflink copy of `.git/objects` would be cheap and safe on btrfs. Not probed.
- **Parent race / dirty parent:** not probed. The materializer refuses a dirty parent and seeds at one instant before launch. Whether to record that instant is open.

### Q3.4 Terminal and teardown

Not entirely a non-issue (`transcripts/tty.txt`, real pty):

```
[default (--new-session)] int: ready size=24 80 | ^C  (wait status 2)     ← no SIGWINCH reached; Ctrl-C killed bwrap, not delivered
[default (--new-session)] eof: hello | hello | cat-saw-EOF
[--no-new-session]        int: ready size=24 80 | got-WINCH size=50 132 | ^Cgot-INT
[--no-new-session]        eof: hello | hello | cat-saw-EOF
```

EOF propagates either way. `--new-session` (setsid, against TIOCSTI injection) **breaks window resize**. This host has `dev.tty.legacy_tiocsti = 0`, so `--new-session` is unneeded here. Where it is 1, the choice is between no resize or a pty proxy like conmon (open question).

Teardown (`teardown.txt`, SIGKILL of the launcher):

```
net=none:  after SIGKILL of the launcher, sandboxed sleep left: none     (--die-with-parent: better than podman, which orphans)
net=pasta: after SIGKILL of the launcher, sandboxed sleep left: 4104728  (pasta is bwrap's parent and does not die with the launcher)
```

The pasta wrapper needs a lifecycle fix: attach pasta to bwrap's netns after start, or give pasta a parent-death signal. That is slice work.

### Q3.5 herdr

Isolated herdr session (`herdr.txt`), with a fake agent named `pi` as the sandbox command (the real pi is installed under `$HOME` and is invisible in the sandbox):

```
no-hint:                 foreground [bwrap]                 agent_not_found
HERDR_AGENT=pi:          {"agent":"pi","status":"idle"}
no-hint, no new-session: foreground [bwrap, bwrap, sleep]   agent_not_found
```

The `HERDR_AGENT` hint works exactly as with `podman run`, and the wrapper shape does not matter. Difference: without `--new-session`, the sandboxed agent process itself is in the pane's foreground group, which never happens with podman (the agent runs under conmon). So herdr might recognise a real agent without the hint. **Untested**, because no real agent binary is visible inside the sandbox.

## Q4: selection and UX

`transcripts/q4.txt`:

```
$ shotgun --backend bwrap repos/repo          # today: not a flag, taken as the repo
shotgun: no such directory: --backend          exit 2
$ cat repos/backend-key/.pi-sandbox  →  backend = "bwrap"
$ shotgun --yolo repos/backend-key
shotgun: .pi-sandbox: unknown key(s): backend  exit 2
```

`probe/q4-flags.rb` adds `--backend` to `CLI::VALUE_FLAGS` and `--allow-backends` to `CLI::LIST_FLAGS` **in memory only**, and runs the real `split_args`:

```
--backend bwrap /r                                                       backend="bwrap"
--backend=bwrap --git /r -- pi                                           backend="bwrap" cmd=["pi"]
/r --backend bwrap                                                       backend=nil cmd=["--backend","bwrap"]  (after the repo it belongs to the command)
--backend docker /r                                                      refused: unknown backend "docker" (available: podman, bwrap)
--allow-backends podman,bwrap --allow-backends podman --backend bwrap /r refused (exit 2, backend_not_allowed): bwrap not in ["podman"]
--allow-backends podman,bwrap --backend bwrap /r                         backend=bwrap
```

Parsing is one table entry per flag; the refusal logic is a stand-in. Threading goes `launch_command` → `Plan.for(…, backend:)` (`exe/shotgun:123`) → the argv dispatch at `lib/shotgun/plan.rb:239–250` (today `Launch.podman_args`/`ComposeLaunch`/`GUILaunch`). `Runner.run` (`exe/shotgun:415`) is the second dispatch point (podman `--name`/`--cidfile`/stop). `.pi-sandbox` stays out because `Override::ALLOWED_KEYS` already rejects `backend`.

Availability on this host: `bwrap --version` → `bubblewrap 0.13.1`; `kernel.unprivileged_userns_clone` → 1; `user.max_user_namespaces` → 504552; `kernel.apparmor_restrict_unprivileged_userns` absent (not Ubuntu); `bwrap --unshare-user … true` → exit 0. A concrete error can name whichever fails. `pasta` and `systemd-run --user` are also hard dependencies of the argv above and need checks too.

## What bwrap can honestly promise, per profile

"Kept" means a probe showed it with the argv above (W1–W4 fixes included).

| Guarantee | repo | gui | compose | gui-compose | Evidence |
|---|---|---|---|---|---|
| repo-only writes | kept | kept | kept | kept | `bwrap-<profile>.txt` write checks = podman's |
| read-only host repo (git mode) | kept **only with a session-private git dir** (`clone` layout); **not** with a linked worktree of the host repo | n/a | n/a | n/a | `roundtrip-clone.txt`, `git-linked.txt`, `bwrap-git.txt` |
| secret masking | kept | kept | kept | kept | `.env` → `[]`; home secrets absent |
| egress allowlist | **not kept** (not probed; non-goal) → refuse `--egress` / `[egress]` | not kept | not kept | not kept | — |
| resource limits | kept via `systemd-run --user --scope` (not bwrap); needs a user systemd manager | same | same | same | `limits.txt`: memory.max 65498251264, memory.swap.max 0, cpu.max 2400000 100000, pids.max 4096 |
| uid remap | **not kept** (host uid; ownership same as keep-id, no subuid isolation) | not kept | not kept (blocks nested multi-uid) | not kept | `uid_map: 1000 0 1` |
| image contract | **not kept** (host `/usr` + selective `/etc`; no provenance or uid/workdir contract; tools under `$HOME` invisible) | not kept | not kept | not kept | `ls /etc: 11 entries` |
| nested engine (compose) | n/a | n/a | **not kept** (only degraded single-uid vfs, no cgroups, ro `/sys`) | not kept | `bwrap-compose-nested*.txt` |
| gui socket (vetted path only) | n/a | kept | n/a | kept (socket part) | `bwrap-gui.txt`, `bwrap-gui-wayland.txt` |
| (not in the pitch list) seccomp / kernel keyring / `/proc` masks / host netns / host env | kept **only with** W1–W4 | same | same | same | `keyring.txt`, `network.txt`, `proc-mask.txt`, `bwrap-repo-leakenv.txt` |

Suggested addition to the pitch's guarantee list: "**no host kernel-keyring, host-netns or host-env reach**" (W1–W3). Podman keeps these implicitly, and a backend could silently fail to.

## Every Podman-specific step bwrap had to replace

1. **`podman run` head, `--rm -i [-t]`** → bwrap is a direct child with inherited stdio. No `-t`, no `--rm` (nothing persists).
2. **`--userns=keep-id:uid=65535,gid=65535`** → nothing (same uid), plus **generated `/etc/passwd`/`group`** for `dev`/`/home/dev`. Under pasta: `--uid/--gid` to undo pasta's root mapping.
3. **compose `--uidmap/--gidmap` ranges** → no unprivileged equivalent (single uid).
4. **`-v host:ctr:opts`, `z` label, `ro,z`** → `--bind`/`--ro-bind` keyed on `ro`; labels dropped. Bind order matters; bwrap creates missing mount points on the host side of rw binds.
5. **The image** (`localhost/shotgun-agent`; `Images` pull/build/verify/snapshot) → host `/usr` ro, `/bin`, `/lib*`, `/sbin` symlinks, selective `/etc`, tmpfs `/tmp`, `/run`, `/var`, `/home`. Nothing verifies a contract.
6. **`-w /workspace`** → `--chdir`.
7. **`-e`** → `--setenv`. **podman's empty host environment** → `--clearenv` (W2).
8. **`--label shotgun.session=<id>`** → no labels.
9. **`Session.running_ids` (`podman ps --filter label=`)** → a pid/pidfd/pidfile in the record plus a liveness check.
10. **`Runner`: `--name`, `--cidfile`, `podman stop/kill` on HUP/TERM** → signal the child or process group. `--die-with-parent` covers launcher death (better than podman), but **pasta breaks it** (it orphans).
11. **TTY: podman `-t` owns raw mode and SIGWINCH** → the inherited tty; `--new-session` vs resize depends on `legacy_tiocsti`.
12. **Named state volume `shotgun-<slug>` at `/home/dev/.pi`** → a host dir under a `PROTECTED_DIRS` root.
13. **Git-mode session volume + in-container `Session.setup_command` clone** → a host-side materializer before launch (private clone, reflink seed, verify, host-side identity).
14. **`Deliver.mountpoint` (`podman volume inspect`)** → the session dir path from the record.
15. **`Deliver::UNSHARE` / `WorkspaceStatus` wrap (`podman unshare`)** → `[]`. **`Deliver.peek_lines`' "`podman unshare ls`" hint** → plain `ls`.
16. **`Clean` / `deliver --clean` (`podman volume rm`)** → `rm -rf <session dir>` (and the state dir).
17. **podman's network** (rootless pasta with no inbound forwarding, generated `resolv.conf`, `host.containers.internal`) → bwrap inside `pasta --config-net -T none -U none --map-guest-addr … --dns-forward …` plus a synthetic `resolv.conf`. The `/etc/hosts` entry for `host.containers.internal` was not done (W1).
18. **Egress** (internal network + proxy container, `Egress.args`) → not ported; refuse.
19. **`Limits.args`** → `systemd-run --user --scope -p MemoryMax/MemorySwapMax/CPUQuota/TasksMax`.
20. **podman default seccomp profile** → `--seccomp FD` with a generated BPF (W3).
21. **crun's fresh session keyring** → blocked by the same filter (W3).
22. **podman `/proc` and `/sys` masks** → `--ro-bind /dev/null` over `/proc/keys` and `/proc/timer_list` (W4); no `/sys` unless bound.
23. **compose: `--device`, `--security-opt seccomp=unconfined/unmask=all`, the image's nested storage config and in-image `podman system service`** → `--dev-bind`; shotgun would have to supply the storage config (vfs, `ignore_chown_errors`) and the service.
24. **gui: `-v socket:/run/user/dev/<name>`, `-e WAYLAND_DISPLAY/XDG_RUNTIME_DIR`, the image's `/run/user/dev`** → `--dir` + `--chmod 0700` + `--bind` + `--setenv`.
25. **`ComposeLaunch`/`GUILaunch` editing the podman argv** (finding `KEEP_ID` and the image index) → must work on a backend-neutral launch description.
26. **`Runner`'s `podman --version` check** → `bwrap --version`, the userns sysctls, `pasta` and `systemd-run --user`.

## Open questions (not decided here)

1. **Git-mode session layout:** the decided linked-worktree-of-host-repo is a widening. Choose between the `clone` layout (works with today's Deliver) and the `private` worktree layout (needs Deliver, `check_clone` and `WorkspaceStatus` changes plus security review). Also open: where session trees live (under which `PROTECTED_DIRS` root) and whether objects get reflinked.
2. **compose on bwrap:** refuse, or ship the degraded single-uid nested engine with documented limits.
3. **Agents and tools under `$HOME`** (mise, npm globals, pi itself) are invisible. Whitelisting `~/.local/share/mise` works through `Paths`, but `Paths.mounts` binds it **rw**, as on podman. Acceptable for a "clone my workstation" backend?
4. **`--new-session` vs window resize** on `legacy_tiocsti = 1` hosts.
5. **Pasta lifecycle:** attach mode vs wrapper, to keep `--die-with-parent`.
6. **Seccomp scope:** keyring-only (probed) or full podman-default parity.
7. **Which host paths make up the "image"** (all of `/usr` incl. `/usr/local`; which `/etc` entries).
8. **Record the parent's seed instant in the session record?**
9. **`running` state** for bwrap sessions (pid/pidfd/pidfile) and stop/kill signals.
10. **The uid** shown inside: host uid vs cosmetic `--uid 65535`.

## Recommendation (Q2–Q4 part)

The probes support a bwrap pitch for **repo and gui**, on four conditions: W1–W4 become non-negotiable argv rules, git mode uses a session-private git dir (not a host worktree), and every guarantee marked "not kept" becomes an up-front refusal (`--egress`, compose). That matches the backend-seam pitch's "refuse, never downgrade" rule. compose and gui-compose should be refused on bwrap until the nested-uid question is answered. The seam should be drawn where the 26 steps above say. They fit "launch description → argv", "session workspace (materialize, locate, inspect, remove)", "process lifecycle (running, stop, kill)" and "availability". The pitch's guarantee list needs a "no host keyring, netns or env reach" line, because a backend can miss it silently.
