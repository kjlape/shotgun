#!/usr/bin/env bash
# Q2/Q3.1: runs inside.sh in the real podman sandbox (shotgun --yolo, fake HOME)
# and in the hand-translated bwrap sandbox for every non-git profile, plus the
# probe-only bwrap variants that show what a naive translation widens.
# Transcripts: $SPIKE_ROOT/transcripts/<backend>-<profile>[-variant].txt
set -uo pipefail
root=${SPIKE_ROOT:-/var/tmp/bwrap-spike-$USER}
here=$(cd "$(dirname "$0")" && pwd)
real_home=$(getent passwd "$(id -un)" | cut -d: -f6)
out=$root/transcripts; mkdir -p "$out"
probe=$(cat "$here/inside.sh")

for p in repo compose gui gui-compose; do
  timeout 180 "$here/shotgun.sh" --yolo "$root/repos/$p" -- sh -c "$probe" inside "$root" "$real_home" \
    </dev/null >"$out/podman-$p.txt" 2>&1
  timeout 60 "$here/bwrap-argv.sh" "$p" -- sh -c "$probe" inside "$root" "$real_home" \
    </dev/null >"$out/bwrap-$p.txt" 2>&1
done
# naive variants (probe only): host netns, host env
timeout 60 "$here/bwrap-argv.sh" repo --net share -- sh -c "$probe" inside "$root" "$real_home" \
  </dev/null >"$out/bwrap-repo-sharenet.txt" 2>&1
timeout 60 "$here/bwrap-argv.sh" repo --leak-env -- sh -c 'echo "env vars: $(env | wc -l)"; echo "names matching TOKEN|KEY|SECRET: $(env | cut -d= -f1 | grep -cE "TOKEN|KEY|SECRET")"; echo "DBUS/XDG_RUNTIME_DIR/WAYLAND set: $(env | cut -d= -f1 | grep -cE "^(DBUS_SESSION_BUS_ADDRESS|XDG_RUNTIME_DIR|WAYLAND_DISPLAY)$")"' \
  </dev/null >"$out/bwrap-repo-leakenv.txt" 2>&1
echo "transcripts in $out"
