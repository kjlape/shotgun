---
status: completed
completed: 2026-09-26
audited: ~
wave: 3
---

# Slice 04 — `compose` profile: nested engine inside the sandbox

**Depends on:** 01-detect-profile, 03-repo-profile-launch
**Parallel with:** 05-gui-wayland-profiles

**Done when:** `bundle exec rake test` passes argv-assembly unit tests; with `SHOTGUN_INTEGRATION=1`, `exe/shotgun run <compose-fixture> -- docker compose up -d` (nested engine) brings up a service whose published port is reachable from inside the sandbox; the integration test asserts a `volumes:` entry pointing at `/home/...` fails to mount because the path does not exist inside the sandbox, and that a `volumes: ./app:/app` entry (inside `/workspace`) succeeds.

---

## Deliverables

### Compose argv assembly — `lib/shotgun/compose_launch.rb`

Functional core: extends `repo` argv with nested-engine support. Pure method composing on top of `podman_args` output for the base profile.

```ruby
class Shotgun::ComposeLaunch
  # Adds, to the base repo launch:
  #   --device /dev/fuse
  #   --security-opt seccomp=unconfined   (nested storage needs it; NOT --privileged)
  #   -e DOCKER_HOST=unix:/run/user/dev/podman/podman.sock  (agent tooling → nested engine only)
  # Storage/config lives in the image, not flags. Never passes any host socket path.
  # @param launch [RepoLaunch]
  # @return [Array<String>]
  def self.compose_args(launch); end
end
```

### Runner & CLI wiring — `lib/shotgun/runner.rb`, `exe/shotgun`

`exe/shotgun run` accepts the `compose` profile: uses `compose_args`, and the printed mount summary gains a `nested engine: podman (in-sandbox)` line. No new commands.

---

## Tests

- `Shotgun::ComposeLaunch.compose_args` includes `--device /dev/fuse` and the nested `DOCKER_HOST` env pointing inside the sandbox, and does **not** include `--privileged` or any `/var/run/docker.sock` host path (invariant test)
- `Shotgun::ComposeLaunch.compose_args` output is a superset of the base repo argv (repo mount + state volume still present)
- CLI: `exe/shotgun run <compose-fixture>` prints `detected profile: compose` and the nested-engine summary line
- Integration (`SHOTGUN_INTEGRATION=1`): nested `docker compose up -d` in a fixture with `volumes: ./app:/app` succeeds and `curl localhost:<published>` responds inside the sandbox; a fixture whose compose file references `/home/<user>/x` fails to mount that host path (error or empty mount), proving the whitelist survives compose
