# Agent can run setuid-root binaries in repo and gui sandboxes

**Severity:** papercut · **Where:** `container/Containerfile:58`, `lib/shotgun/launch.rb:72` (`Launch.podman_args`)
**Estimated effort:** dollar
**Estimated value:** dollar

The default image adds setuid to `newuidmap`/`newgidmap` for the nested engine but leaves every other setuid/setgid bit Alpine ships. The agent container is launched without `--security-opt no-new-privileges` or `--cap-drop`, in every profile, including `repo` and `gui`, which run no nested engine. So `dev` (uid 65535) can run setuid-root programs and act as container root through them. The egress proxy (`lib/shotgun/egress.rb:254`) and the image probe (`lib/shotgun/images/verify.rb:14`) already drop every capability and set `no-new-privileges`. The agent container does neither.

This is defence in depth, not a host escape. Under rootless podman with `--userns=keep-id:uid=65535`, container root maps to the first host subuid (uid_map `0 1 65535` inside podman's namespace, so host uid 100000 here). That host user has fewer rights than the launching user, who owns `dev`. No path to the host was found or tried.

**Repro:**
1. Image inventory (`localhost/shotgun-agent:latest`, built 2026-12-05): `podman run --rm --entrypoint sh localhost/shotgun-agent:latest -c 'find / -xdev -perm /6000 -type f'` lists setuid-root `chage chfn chsh gpasswd passwd fusermount3 newuidmap newgidmap` and setgid-shadow `unix_chkpwd`. `/bin/busybox` is not setuid, so `su` (a busybox link) prints `su: must be suid to work properly`. Root's shadow entry is `root:*::0:::::`: no password login, but not locked with `!` the way `passwd -l` would leave it. No sudo or doas is installed.
2. A real `repo` launch on a plain tmp git repo: `exe/shotgun --yolo <repo> -- sh -c '…'`. As `dev`, `/proc/self/status` shows `NoNewPrivs: 0`, `CapPrm/CapEff/CapInh/CapAmb: 0`, `CapBnd: 00000000800405fb`, `Seccomp: 2`. A setuid-root binary started from there gets that bounding set, which includes CAP_SETUID, CAP_SETGID, CAP_CHOWN, CAP_DAC_OVERRIDE, CAP_FOWNER, CAP_SYS_CHROOT and CAP_SETFCAP. Observed effects:
   - `cat /etc/shadow` is denied, but `passwd -S dev` reads it (`dev L 2026-12-05 …`).
   - `chsh -s /bin/bash dev` exits 0 and rewrites the root-owned `/etc/passwd` (dev's shell goes from `/bin/sh` to `/bin/bash`).
   - `chfn -f probe dev` is refused (`Permission denied.`).
3. `SHOTGUN_NO_LAUNCH=1 exe/shotgun --yolo <fixture copy> -- sh` for `plain-repo`, `gui-repo`, `compose-repo` and `gui-compose-repo`: none of the four argvs contains `no-new-privileges` or `--cap-drop`. Compose and gui-compose add `--device /dev/fuse --device /dev/net/tun --security-opt seccomp=unconfined --security-opt unmask=all`.
4. Whether `no-new-privileges` would break compose: this was tested, not assumed. The compose profile's uid/gid maps, devices and security opts were run by hand, with the image's shell as the command. Without the flag, `podman unshare cat /proc/self/uid_map` prints the nested mapping. With `--security-opt=no-new-privileges` (`NoNewPrivs: 1`), every nested podman call fails: `newuidmap: Could not set caps` / `cannot set up namespace using "/usr/bin/newuidmap"`. So the flag must stay off `compose`/`gui-compose`.

**Impact:**
- **Who is exposed:** any agent session in `repo` or `gui`. Those profiles need no setuid at all: they get no `/dev/fuse`, so `fusermount3` has nothing to do, and they run no nested engine.
- **What the agent can do today:** act as container root, but only within what the shadow tools allow (proven: rewrite `/etc/passwd` shells, read shadow status).
- **What a future bug would add:** a bug in any of those setuid tools would give the agent full container root with the bounding set above. That root can, for example, create root-owned files in `/workspace`. On the host those files belong to a subuid that the user cannot delete without `podman unshare`.
- **Repo-supplied images:** custom images (`Containerfile` repos) get the same launch flags, so only a launch-side fix covers them.
- **What stays safe:** host isolation itself is unchanged. `--rm` discards rootfs edits when the session ends.

**Fix direction:**
- **Image:** in `container/Containerfile`, after the `chmod u+s` line, run `find / -xdev -perm /6000 -type f ! -name newuidmap ! -name newgidmap -exec chmod ug-s {} + && passwd -l root`.
- **Launch:** add `--security-opt no-new-privileges` and `--cap-drop=all` to the `repo` and `gui` argvs, never `compose`/`gui-compose` (see repro step 4). `ComposeLaunch` builds on `Launch.podman_args`, so add the flags where the profile is known, or have compose take them out. Run the integration suite after the change.
- **Image contract (optional):** extend the built-image check in `lib/shotgun/images/verify.rb` (`PROBE_SCRIPT`) to report setuid/setgid files other than `newuidmap`/`newgidmap`. That covers repo-supplied images for compose profiles.
- **Docs:** update the per-profile guarantees in `docs/profiles.md`, as AGENTS.md requires when sandbox reach changes.

## Open Questions

- Whether `--cap-drop=all` with `no-new-privileges` breaks anything the agents run in `repo`/`gui`. Codex's bubblewrap and Claude Code's own sandbox create unprivileged user namespaces, and that should still work. This was not tested. The integration suite (`state_broker_integration_test.rb`, the gui tests) is the check.
- The image tested was built 2026-12-05. A rebuild could pull a different set of setuid binaries from Alpine.

## Decision

Fixed on `cycle/sandbox-bug-fixes` (2a0cb9e): the image keeps setuid only on `newuidmap`/`newgidmap`, and `repo`/`gui` launch with `--cap-drop=all` and `no-new-privileges`. `compose`/`gui-compose` can't have those flags. Skipped: the optional image-contract probe; a scaffolded image run under compose still carries its own setuid programs. Verified on the merged branch with a rebuilt default image: 994 unit runs and every integration file green, except three `run_integration_test.rb` tests (HUP, TERM, parallel sessions), not run because they remove other sessions' sandboxes.
