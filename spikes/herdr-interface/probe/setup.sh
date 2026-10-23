#!/usr/bin/env bash
# Idempotent setup for the herdr interface spike (slice 01).
# Creates throwaway repos under $SPIKE_ROOT (default: $TMPDIR/herdr-spike), one per
# agent (a repo allows one containerfile), each with a .pi-sandbox that points at
# a scratch image copied from ../images. Prints the shotgun commands to run in a
# herdr pane. Touches nothing outside $SPIKE_ROOT and the local podman image store.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
images=$here/../images
root=${SPIKE_ROOT:-${TMPDIR:-/tmp}/herdr-spike}
repo_root=$(cd "$here/../../.." && pwd)
# bundle exec: the gems (toml-rb) are not installed system-wide
shotgun="env BUNDLE_GEMFILE=$repo_root/Gemfile bundle exec $repo_root/exe/shotgun"
agents=${SPIKE_AGENTS:-"claude codex"}

mkdir -p "$root"

# Repo dirs get neutral names (r0 = pi, r1.. = the other agents in SPIKE_AGENTS
# order): herdr appears to read the foreground argv, so a repo directory named
# "pi" or "claude" would be a false positive for recognition (see findings.md).
repo_name() {
  local i=1 x
  for x in $agents; do
    [ "$x" = "$1" ] && { echo "r$i"; return; }
    i=$((i + 1))
  done
}

make_repo() { # <name> [agent]
  local dir=$root/$1 agent=${2:-}
  if [ ! -d "$dir/.git" ]; then
    mkdir -p "$dir"
    git -C "$dir" init -q
    printf '# throwaway repo for the herdr spike\n' > "$dir/README.md"
    git -C "$dir" add README.md
    git -C "$dir" -c user.name=spike -c user.email=spike@example.invalid commit -q -m "initial commit"
  fi
  if [ -n "$agent" ]; then
    cp "$images/$agent.Containerfile" "$dir/Containerfile"
    printf 'containerfile = "Containerfile"\n' > "$dir/.pi-sandbox"
  fi
}

make_repo r0
for a in $agents; do
  make_repo "$(repo_name "$a")" "$a"
  # build ahead so the first launch in a pane is quick; shotgun rebuilds from
  # the approved bytes itself, this just fails early if the image cannot build
  podman build -q -t "localhost/herdr-spike-$a:probe" -f "$root/$(repo_name "$a")/Containerfile" "$root/$(repo_name "$a")" >/dev/null
done

echo "repos under $root"
echo "run these inside a herdr pane (add HERDR_AGENT=<agent> to test the hint):"
echo "  $shotgun $root/r0"
for a in $agents; do
  echo "  $shotgun --yolo $root/$(repo_name "$a") -- $a"
  echo "  HERDR_AGENT=$a $shotgun --yolo $root/$(repo_name "$a") -- $a"
done

cat <<TXT

isolated herdr session (does not touch your default session; the HERDR_* variables
of any herdr pane you are in must be unset, or --session is overridden by them):
  H="env -u HERDR_PANE_ID -u HERDR_BIN_PATH -u HERDR_ENV -u HERDR_TAB_ID -u HERDR_SOCKET_PATH -u HERDR_WORKSPACE_ID herdr --session shotgun-spike"
  setsid \$H server >/dev/null 2>&1 &            # headless server, no TTY needed
  \$H workspace create --label probe --no-focus   # -> root_pane.pane_id
  \$H pane run <pane_id> '<one of the commands above>'
  \$H agent list; \$H agent explain <pane_id>
  \$H pane close <pane_id>; \$H server stop
TXT
