#!/usr/bin/env bash
# Q3.3 session-state round trip for one layout (see materialize.sh):
#   1. shotgun dry run (SHOTGUN_NO_LAUNCH=1, --session-id <id>) writes the real
#      git-mode session record + exit record in the fake home
#   2. materialize.sh <layout> seeds the session tree under <sessions_root>/<id>
#   3. bwrap (git profile: /host ro, tree rw at /workspace) runs an "agent" that
#      commits, and tries to write /host
#   4. the real `shotgun deliver` path (deliver-driver.rb) lands shotgun/<id>
#   5. the branch is shown on the main checkout; clean-up is shown per layout
#   roundtrip.sh <clone|private> <id> [sessions_root]
set -uo pipefail
layout=$1 id=$2
root=${SPIKE_ROOT:-/var/tmp/bwrap-spike-$USER}
sroot=${3:-$root/sessions}
here=$(cd "$(dirname "$0")" && pwd)
repo=$root/repos/git
dest=$sroot/$id
repo_root=$(cd "$here/../../.." && pwd)
run() { printf '\n$ %s\n' "$*"; "$@"; }
fake() { env HOME="$root/home" "$@"; }

run env SHOTGUN_NO_LAUNCH=1 "$here/shotgun.sh" --yolo --session-id "$id" "$repo" 2>&1 | grep -E 'session|git mode|private clone|read-only'
rec=$(ls "$root"/home/.config/shotgun/sessions/shotgun-git-*/"$id".json)
printf '\nrecord: volume=%s branch=%s base=%s\n' "$(jq -r .volume "$rec")" "$(jq -r .branch "$rec")" "$(jq -r .base "$rec" | cut -c1-12)"
mkdir -p "$sroot"
run fake "$here/materialize.sh" "$layout" "$repo" "$id" "$dest" || exit 1

if [ "$layout" = private ]; then tree=$dest/tree; extra=(--sessiongit "$dest/.git"); else tree=$dest; extra=(); fi
printf '\n$ bwrap-argv.sh git --workspace %s %s -- <agent script>\n' "$tree" "${extra[*]}"
timeout 60 "$here/bwrap-argv.sh" git --workspace "$tree" "${extra[@]}" -- sh -c '
  echo "in sandbox: $(id -un) at $(pwd), HOME=$HOME"
  git status --short --branch | head -2
  echo "node_modules seeded: $(ls node_modules 2>&1)"
  echo "identity: $(git config user.name) <$(git config user.email)>"
  for f in /host/README.md /host/.git/config /host/.git/refs/heads/main; do (echo x >> "$f") 2>/dev/null && echo "WROTE $f" || echo "cannot write $f"; done
  git -C /host status --short 2>&1 | head -1
  printf "export const answer = 42\n" > answer.js
  git add answer.js && git commit -qm "agent: add answer.js" && git log --oneline -2
' </dev/null 2>&1 | grep -v '^argv'

printf '\n$ shotgun deliver %s   # real CLI path, podman touchpoints swapped (deliver-driver.rb)\n' "$repo"
(cd /tmp && env HOME="$root/home" SPIKE_SESSIONS="$sroot" BUNDLE_GEMFILE="$repo_root/Gemfile" \
  bundle exec ruby "$here/deliver-driver.rb" "$repo"); echo "exit $?"
run git -C "$repo" branch -v
run git -C "$repo" log --oneline -2 "shotgun/$id"
run git -C "$repo" status --short
