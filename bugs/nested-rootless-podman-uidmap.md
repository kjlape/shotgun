# Bug: nested rootless Podman fails to init storage inside the sandbox

**Status:** unresolved — nested engine gets through namespace setup but fails
creating ID-mapped container storage ("container ID 0 cannot be mapped to a
host ID"). Repo/gui profiles are unaffected; `repo` and `gui` integration
tests pass.

**Slice:** `slices/shotgun-sandbox-launcher/04-compose-nested-engine.md`
**Repro:** `SHOTGUN_INTEGRATION=1 bundle exec rake test` →
`Shotgun::ComposeIntegrationTest#test_in_sandbox_volume_mount_survives_compose`
fails with exit 1; or manually:

```
./exe/shotgun run <compose-fixture> -- podman info
```

## Environment

- Podman 6.1.1, rootless, host uid/gid 1000, `/dev/fuse` present, amd64
- Agent image: `container/Containerfile` (Alpine 3.20 + podman,
  podman-docker/podman-compose, fuse3, `dev` user uid 1000, vfs storage via
  `container/storage.conf`)

## What we learned, step by step

1. **`--userns=keep-id` maps exactly one uid.** Nested `newuidmap` needs to
   write a range (`0→own uid, 1..65536→subuids`); with keep-id the sandbox has
   no other ids mapped, so nested podman fails with
   `newuidmap: write to uid_map failed: Operation not permitted`.
   Corroborated by podman#15419 and the LXD/docker-in-LXC reports: **the ids a
   nested engine writes into `uid_map` must already exist in the outer
   container's mapping.**

2. **Setuid bits are stripped from the image.** `newuidmap`/`newgidmap` ship
   setuid in the distro package but `podman build` (buildah) strips it; the
   image must `chmod u+s` both binaries. Without it: "should have setuid or
   have filecaps setuid" / "Failed to check for setuid … invalid argument".
   Even `--privileged` doesn't help — it's an image-content issue.

3. **CAP_SETUID/CAP_SETGID are needed** for newuidmap to write maps inside the
   container (well-known rootless-in-LXC failure mode).

4. **Ids written by nested newuidmap are *sandbox-namespace* ids**, so the
   image's `/etc/subuid` must be expressed in those ids, not host ids. We
   changed the launcher's compose profile from `--userns=keep-id` to explicit
   range maps:
   - `--uidmap 1000:0:1 --gidmap 1000:0:1` — dev(1000) ↔ host uid 1000
     (repo files keep ownership; equivalent of keep-id for the one uid)
   - `--uidmap 65537:1:65536 --gidmap 65537:1:65536` — sandbox uids
     65537..131072 ↔ host subuids 100000..165535 (rootless `from_id` values
     are relative to the host podman userns: 0 = user, 1..65536 = subuids)
   and set `/etc/subuid` to `dev:65537:65536` so newuidmap's validation
   matches what the kernel allows. This got newuidmap working — nested
   namespace setup now succeeds.

5. **Also fixed en route:**
   - image `COPY` left `~/.config` root-owned → podman's ownership check
     failed ("path … exists and it is not owned by the current user").
     `chown -R dev:dev /home/dev/.config` after COPY.
   - `/run/user/dev` doesn't exist in the image; pre-created (owned dev) since
     the sandbox process can't create it (`/run/user` is root-owned).
   - Runner bug (unrelated to nesting, found by integration tests): PTY
     forwarding needed a reader thread draining master→stdout, and closing the
     master before the reader drained loses output; PTY.spawn's block return
     value is discarded in Ruby 4, so the exit code must be captured in a
     variable. Raw mode must be gated on `$stdin.tty?`.
   - `podman run <image> -- cmd` does **not** work: the OCI runtime treats the
     post-image `--` as a literal command (exit 127). The launcher now passes
     the command without a separator.

## Current failure

```
Error: creating container storage: creating an ID-mapped copy of layer
"b125b90cd8ee…": creating copy of template layer … : container ID 0 cannot
be mapped to a host ID
```

Nested podman successfully creates its userns, then fails while making an
ID-mapped copy of the image layer for nested storage. Interpretation (not yet
verified): the inner podman's *own* mapping is somehow still single-uid —
i.e., it isn't picking up `dev:65537:65536` from `/etc/subuid` (or expects the
ids in a different namespace convention), so chown to its intermediate
"container ID 0" can't be resolved.

## Candidate next steps

1. Inspect `podman info --format '{{json .Host.IDMappings}}'` *inside* the
   sandbox (blocked today because `podman info` itself hits the storage error
   — try `podman --storage-driver=vfs info` or a scratch graphroot via
   `--root`/`--runroot` pointed at fresh dirs to bypass the broken store).
2. Verify what ids the *nested* newuidmap actually wrote: run `cat /proc/self/uid_map`
   from inside a `podman unshare`-equivalent, or check whether the nested
   podman logs a "single mapping" warning.
3. Try aligning conventions: set image `/etc/subuid` to `dev:1:65536` (i.e.,
   the sandbox's *own* view: sandbox uid 1000's "subuids" are the sandbox uids
   65537..131072, but newuidmap may want the parent-visible numbers we
   already used — confirm which one podman 6 passes to newuidmap by strace-ing
   the nested invocation).
4. Alternative: sidestep id-mapped layer copies by giving the nested engine a
   storage driver/mode that doesn't chown layers (e.g. pre-pull images into
   the agent image's graphroot at build time, or `--storage-driver=vfs` with
   `ignore_image_config_vol`-style hints), or run the nested engine with the
   `podman machine`-style helper.
5. Reference material: podman#15419 (nested rootless recipe),
   podman#27411 (WSL PinP subuid range limits), podman#20386 discussion
   ("allowed ids in the nested container had to fit within the limits
   specified in the outer host" — the governing invariant).

## Files touched while chasing this

- `container/Containerfile`, `container/storage.conf` — agent image
- `lib/shotgun/compose_launch.rb` — compose profile: replaces keep-id with
  explicit `--uidmap/--gidmap` range maps (UID_MAPS constant)
- `lib/shotgun/launch.rb` — no post-image `--` separator (podman quirk)
- `lib/shotgun/runner.rb` — PTY reader thread, tty-gated raw mode, SHOTGUN_NO_LAUNCH test hook
- `test/shotgun/` — cli tests dry-run via `SHOTGUN_NO_LAUNCH=1`; compose
  launch tests assert the range maps and the keep-id replacement

Unit suite: 63 runs green. Integration: repo + gui jail tests pass; only the
nested-compose test fails with the storage-mapping error above.
