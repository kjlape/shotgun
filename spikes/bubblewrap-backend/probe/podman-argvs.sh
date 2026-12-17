#!/usr/bin/env bash
# Prints the podman argv shotgun would run for each probe repo (SHOTGUN_NO_LAUNCH=1,
# nothing launches, no podman call). These are the inputs the hand-translated
# bwrap argvs in bwrap-argv.sh are diffed against. Output: $SPIKE_ROOT/argv/<name>.txt
set -euo pipefail
root=${SPIKE_ROOT:-/var/tmp/bwrap-spike-$USER}
here=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$here/../../.." && pwd)
mkdir -p "$root/argv"

shotgun() {
  # fake HOME: approvals, session records and forwarded agent files all come
  # from $SPIKE_ROOT/home; gems still resolve (they live outside HOME dotdirs
  # bundler needs). WAYLAND/XDG point at the real compositor socket path, which
  # the dry run only names, never opens.
  (cd /tmp && env HOME="$root/home" SHOTGUN_NO_LAUNCH=1 \
     WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-1}" XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" \
     BUNDLE_GEMFILE="$repo_root/Gemfile" bundle exec "$repo_root/exe/shotgun" "$@")
}

for name in repo compose gui gui-compose git; do
  shotgun --yolo --session-id "probe-$name" "$root/repos/$name" >"$root/argv/$name.log" 2>&1 || true
  grep '^shotgun: would run: ' "$root/argv/$name.log" | sed 's/^shotgun: would run: //' >"$root/argv/$name.txt"
  echo "== $name"; cat "$root/argv/$name.txt"
done
