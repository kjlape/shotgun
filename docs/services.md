# Running an app's services: in the image or with compose

A typical case: a Rails app with Postgres and Redis, whose developers run the
database and cache with `docker compose up` from a `docker-compose.yml`, and
whose test suite needs both. An agent in Shotgun can get those services in two
ways. This guide compares them and shows the first one, which is the
recommended way for unattended agents.

## Option 1: services inside the agent image (recommended)

Install the Postgres and Redis servers in the repo's own sandbox image and
start them inside the sandbox at the start of a session. The repo stays on
the **`repo` profile**: no nested container engine, no extra devices, no
relaxed seccomp.

### 1. Build an image with the servers in it

Run `shotgun scaffold` in the repo. It writes `sandbox/Containerfile` (the
default image's recipe, with the image contract already in place) and sets
`containerfile = "sandbox/Containerfile"` in `.pi-sandbox`. Then edit the
recipe's marked sections. The scaffold has a commented "your app's stack"
hint for a Rails app:

```dockerfile
FROM docker.io/library/ruby:3.3-alpine
RUN apk add --no-cache build-base libpq-dev yaml-dev libxml2-dev libxslt-dev \
      zlib-dev gcompat tzdata chromium postgresql16 postgresql16-client redis
ENV BUNDLE_PATH=/workspace/vendor/bundle
```

Keep the scaffold's `apk add` line for Shotgun's own tools and the image
contract lines (user `dev` with uid/gid 65535, `WORKDIR /workspace`, the
entrypoint), and install the agent you run. Only the default image ships
Claude Code and Codex; see the scaffold's "other agents" hint and
[profiles.md, Agents](profiles.md#agents). A complete recipe, with node 20,
yarn and Claude Code, is in Shotgun's repo at
`test/fixtures/rails-app-containerfile/sandbox/Containerfile`. The
integration suite builds it, runs it through the contract check, and starts
its services.

`BUNDLE_PATH` points into the workspace because the image's own gem
directory is owned by root, and the workspace is the only writable place
that lasts beyond one session. Add `vendor/bundle` to `.gitignore`.

The first launch shows the recipe and asks to approve it; the approval is
tied to the file's exact bytes (see [profiles.md, Sandbox
image](profiles.md#sandbox-image)). Approve it once, interactively, before
any unattended run: a headless launch never builds a recipe nobody approved.

### 2. Start the services in the session

The sandbox runs as the unprivileged `dev` user and has no init system, so
the app starts its own servers. Commit a script like this one
(`bin/sandbox-services`) and run it before the test suite:

```sh
#!/bin/sh
set -eu
dir=${SERVICES_DIR:-/tmp/services}
mkdir -p "$dir"

if [ ! -s "$dir/postgres/PG_VERSION" ]; then
  initdb --pgdata "$dir/postgres" --username postgres --auth trust >"$dir/initdb.log" 2>&1
fi
if ! pg_ctl --pgdata "$dir/postgres" status >/dev/null 2>&1; then
  pg_ctl --pgdata "$dir/postgres" --log "$dir/postgres.log" --wait \
    --options "-c listen_addresses=localhost -c unix_socket_directories=$dir" start >/dev/null
fi

if ! redis-cli -h 127.0.0.1 ping >/dev/null 2>&1; then
  redis-server --bind 127.0.0.1 --port 6379 --dir "$dir" --daemonize yes \
    --logfile "$dir/redis.log" --save '' --appendonly no
fi

echo "DATABASE_URL=postgres://postgres@localhost:5432"
echo "REDIS_URL=redis://localhost:6379/0"
```

Then, inside the sandbox:

```sh
eval "$(bin/sandbox-services | sed 's/^/export /')"
bin/rails db:prepare && bin/rspec spec/models
```

Notes:

- **Data lives in `/tmp/services`**, which goes away with the sandbox, so
  every session starts from an empty database. That suits unattended runs:
  no state from a previous run leaks into the next. To keep a database
  between sessions, set `SERVICES_DIR` to a gitignored directory in the
  workspace (such as `tmp/services`). The agent can read and change it
  there, as it can every other workspace file.
- **Postgres's socket goes in the same directory.** Its default,
  `/run/postgresql`, isn't writable by `dev`. Connect over TCP on
  `localhost`, as the URLs above do.
- **Both servers listen on localhost only.** Every sandbox has its own
  network namespace, so parallel sessions don't collide on port 5432, and
  nothing outside the sandbox can reach them. `--egress` doesn't affect
  them: loopback isn't egress.
- **Point the app at them.** For example, `config/database.yml` reads
  `ENV["DATABASE_URL"]` in development and test. Where the app reads
  `.env` files, remember that Shotgun masks them (they read as empty in
  the sandbox; see [profiles.md](profiles.md#secret-files-in-the-repo)), so
  pass the URLs through the environment, not `.env`.
- **The services count against the sandbox's limits** (memory, CPUs,
  pids; see [profiles.md, Resource limits](profiles.md#resource-limits)).
  Postgres and Redis at test-suite size fit well within the defaults.

### Unattended launch

```sh
shotgun --headless --egress --allow-profiles repo --agent claude \
  --events run.jsonl path/to/app -- claude -p "make the failing spec pass"
```

`--allow-profiles repo` turns the choice into a guard: if a `compose.yml` or
a `profile` pin ever moves the repo off the `repo` profile, the launch is
refused (exit 2, `refusal: "profile_not_allowed"`) instead of running with
the wider profile.

## Option 2: compose (the `compose` profile)

Keep `docker-compose.yml` as the developers use it. Shotgun detects it and
picks the `compose` profile: a rootless podman engine runs **inside** the
sandbox, and `docker compose up -d db redis` works against it (see
[profiles.md, compose](profiles.md#compose)). The host's container socket is
never involved, and `volumes:` entries can only bind paths inside the
sandbox.

What it costs:

- **A wider sandbox.** The `compose` profile adds `/dev/fuse` and
  `/dev/net/tun`, `seccomp=unconfined` and `unmask=all` (nested storage and
  `/proc` mounts need them). It is still rootless and still sees only the
  repo, but it gives the agent much more kernel surface than `repo` does.
  This is the widest profile an unattended agent would otherwise get.
- **Slow, disk-hungry storage.** The nested engine uses `vfs` storage, which
  copies every image layer in full instead of overlaying it. `postgres:16`
  and `redis:7` take a while to unpack, and the space counts against the
  sandbox.
- **Images are pulled on every launch.** The nested engine's image store is
  in the sandbox's own writable layer, which is removed when the session
  ends. Under `--egress`, the pulls go through the allowlist proxy (Docker
  Hub, GHCR and Quay are on the built-in list).
- **More moving parts.** The nested engine's network (slirp4netns) and
  service start-up add latency and failure modes to every run.

Healthchecks work, so `depends_on: condition: service_healthy` does too.
Podman normally has systemd run them; the sandbox has none, so Shotgun runs
each container's check itself: first when the container starts, then at its
`interval`. Compose's `start_interval` is ignored (podman drops it without a
startup command), so a service with a long `interval` that fails its first
check waits that long for the next one. An image built from your own recipe
runs no healthchecks if it was scaffolded before Shotgun did this: replace
its embedded-files `RUN` with the one a fresh `shotgun scaffold` writes.

What it buys: the services run exactly as the developers' `docker-compose.yml`
describes them (same images, same versions, same config). There is no second
recipe to keep in step.

For unattended runs on a compose repo, allow the profile explicitly:
`--allow-profiles repo,compose`. Without `--allow-profiles`, a headless
launch accepts whatever profile the repo resolves to.

## Choosing

| | In the image (`repo`) | Compose (`compose`) |
|---|---|---|
| Sandbox surface | narrowest | nested engine, extra devices, seccomp off |
| Start-up | seconds (servers already installed) | image pull and `vfs` unpack every launch |
| Disk | the image, once | each nested image again per session |
| Matches the developers' setup | a second recipe to keep in step | exactly |
| Unattended guard | `--allow-profiles repo` | `--allow-profiles repo,compose` |
| Changing service versions | edit the recipe, re-approve once | edit `docker-compose.yml` |

Prefer the image for agents, unattended ones above all. Use compose when the
services can't run as an unprivileged process in one container (several
interdependent services with their own images, or software only shipped as a
container image), or when matching the developers' compose file exactly is
worth the wider sandbox.
