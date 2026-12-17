#!/usr/bin/env bash
# Runs this worktree's shotgun against the probe repos with the FAKE home, so
# approvals, session records and forwarded agent files never touch the real
# ones. podman itself still uses the real rootless store (XDG_DATA_HOME /
# XDG_CONFIG_HOME point at it): the probes launch the existing
# localhost/shotgun-agent image, they never pull or build.
#   shotgun.sh <shotgun args…>
set -euo pipefail
root=${SPIKE_ROOT:-/var/tmp/bwrap-spike-$USER}
here=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$here/../../.." && pwd)
real_home=$(getent passwd "$(id -un)" | cut -d: -f6)
cd /tmp
exec env HOME="$root/home" XDG_DATA_HOME="$real_home/.local/share" XDG_CONFIG_HOME="$real_home/.config" \
  WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-1}" XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" \
  BUNDLE_GEMFILE="$repo_root/Gemfile" bundle exec "$repo_root/exe/shotgun" "$@"
