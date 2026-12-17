#!/usr/bin/env bash
# Q2: intentionally-invalid .pi-sandbox whitelists. Paths vets them before any
# argv is built, so the refusal is the same whichever backend would consume the
# mounts: a bwrap argv can only bind what Paths.mounts hands it.
set -uo pipefail
root=${SPIKE_ROOT:-/var/tmp/bwrap-spike-$USER}
here=$(cd "$(dirname "$0")" && pwd)
for entry in '~/.ssh' '~/.config' '~/.local/state/shotgun' '/run/user/1000' '../git' '~/projects'; do
  d=$root/repos/refuse; rm -rf "$d"; mkdir -p "$d"; git -C "$d" init -q --template=
  printf 'paths = ["%s"]\n' "$entry" > "$d/.pi-sandbox"
  printf '\n$ .pi-sandbox: paths = ["%s"]\n' "$entry"
  env SHOTGUN_NO_LAUNCH=1 "$here/shotgun.sh" --yolo "$d" 2>&1 | grep -v '^usage:' | head -2; echo "exit ${PIPESTATUS[0]}"
done
rm -rf "$root/repos/refuse"
