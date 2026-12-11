# Nested healthchecks never run, so `condition: service_healthy` hangs forever

**Severity:** serious · **Where:** `container/entrypoint.sh:6-16` (nested engine setup), `container/Containerfile:7-12` (no systemd)
**Estimated effort:** dollar
**Estimated value:** hamilton

Podman schedules healthchecks with systemd transient timers. The sandbox image (Alpine, podman 5.8.11, cgroup manager `cgroupfs`, events logger `file`) has no systemd, `systemctl` or `systemd-run`, and nothing else runs the checks. Podman has no non-systemd fallback, so in a `compose` sandbox every nested container with a healthcheck stays at `starting` with an empty health log. `podman-compose up` waits on `podman wait --condition=healthy <svc>` and never returns, and the Docker-API socket reports the same `starting`.

**Repro:**
Tmp git repo with this `compose.yaml` (`exe/shotgun detect <repo>` prints `compose`):

```yaml
services:
  db:
    image: docker.io/library/busybox:latest
    command: ["sleep", "infinity"]
    healthcheck: { test: ["CMD", "true"], interval: 2s, timeout: 2s, retries: 3 }
  app:
    image: docker.io/library/busybox:latest
    command: ["sh", "-c", "echo APP_STARTED; sleep infinity"]
    depends_on: { db: { condition: service_healthy } }
```

`exe/shotgun --yolo <repo> -- sh run.sh`, where `run.sh` starts `timeout -k 5 60 podman-compose up -d` in the background, then inspects the containers. Observed:

```
workspace_db_1 Up 19 seconds (starting)
workspace_app_1 Created
interval=2s test=[CMD-SHELL true]
starting failingstreak=0 log=0        # at +20s, +25s, +30s: the check never ran
  351 podman wait --condition=healthy workspace_db_1
--- manual healthcheck run
podman healthcheck run workspace_db_1  → exit 0
healthy log=1
workspace_db_1 Up 42 seconds (healthy)
workspace_app_1 Up 8 seconds          # compose exit=0, app logs APP_STARTED
```

The check itself passes. Only the scheduling is missing: one manual `podman healthcheck run` releases the dependency. The plain engine shows the same thing: `podman run -d --health-cmd true --health-interval 1s busybox sleep infinity`, then 15 s later `podman inspect` gives `starting log=0`, and `curl --unix-socket $DOCKER_HOST_PATH http://d/containers/hc/json` gives `"Health":{"Status":"starting"`.

Compose tools in the image: only `podman-compose` 1.6.0. `docker-compose` v2 is not installed, and `docker compose` (from `podman-docker`) goes to podman-compose. Docker-API clients (testcontainers' healthcheck wait strategy, Docker SDKs) read the same never-updated status through the socket, so they hang too.

**Impact:**
Any compose stack that gates a service on `service_healthy` (a typical app + database setup) never comes up inside the sandbox. `podman-compose up` blocks until something kills it, and the agent can't tell why. `podman ps` just says `(starting)`. Containers without healthchecks, and `depends_on` without a condition, are not affected. The workaround is to know about the problem and run `podman healthcheck run` by hand, or to edit the user's compose file.

**Fix direction:**
Run the checks from the entrypoint, only when the nested engine runs (inside the `unix:*` branch at `container/entrypoint.sh:6-16`, next to `podman system service`). A sibling project fixed the same problem with this loop in its init:

```sh
while sleep 5; do
  for c in $(podman ps -q --filter health=starting --filter health=healthy --filter health=unhealthy); do
    podman healthcheck run "$c"
  done
done >/dev/null 2>&1 &
```

Watch for:
- **Orphaned loop.** After `exec "$@"` the loop belongs to the agent's process tree, not the entrypoint. It must not keep the container alive or get in the way of `shotgun stop`/`kill`. It also must not print to the agent's terminal, so redirect its output.
- **Pids and CPU.** Every tick forks `podman ps` plus one `podman healthcheck run` per container, which counts against `--pids-limit` (default 4096) and takes podman's storage locks. A hung check can pile up runs, so consider `timeout` around each run.
- **Semantics.** A fixed 5 s tick ignores each container's `interval`, `start_period` and `retries`. Slow or heavy checks (`interval: 30s`) would run six times as often, and a sub-5 s interval gets coarser. Reading `.Config.Healthcheck.Interval` per container is the faithful version, if that's worth the complexity.
- **`--egress`/`gui-compose`.** The loop should behave the same in every profile that starts the nested engine.

An integration test along the lines of the repro (with `service_healthy`, `podman-compose up` returns within a bound) would guard it. It needs network access for the image pull.

## Open Questions

- In a first attempt, `timeout 90 podman-compose up -d` did not end the session, and the outer 400 s timeout killed shotgun (exit 137). The later runs (background `up`, `timeout -k`) did not hang this way. It's unconfirmed whether `podman-compose` leaves its `podman wait` child behind when it gets SIGTERM.
- Not checked: whether `healthcheck_events` or any other `containers.conf` key changes the scheduling. None of the keys in the stock `containers.conf` are about the timer backend.

## Decision

Fixed on `cycle/sandbox-bug-fixes` (cc68755): the entrypoint runs `container/healthchecks.sh`, which runs each nested container's check on its own interval. Known limits: compose's `start_interval` is ignored (podman drops it), and images scaffolded earlier need re-scaffolding. Verified on the merged branch with a rebuilt default image: 994 unit runs and every integration file green, except three `run_integration_test.rb` tests (HUP, TERM, parallel sessions), not run because they remove other sessions' sandboxes.
