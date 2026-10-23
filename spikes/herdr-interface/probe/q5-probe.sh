#!/usr/bin/env bash
# Q5 probe: what of herdr's host-side wiring is visible inside a Shotgun sandbox?
# Run this INSIDE a herdr pane (so the pane has HERDR_* set), against the pi throwaway repo:
#   H pane run <pane> "bash spikes/herdr-interface/probe/q5-probe.sh $SPIKE_ROOT/r0"
# It launches shotgun with `sh -c <probe>` as the agent command and writes the sandbox's view to
# <repo>/q5.txt (a file in the repo; delete it afterwards). Read-only observation; widens nothing.
set -euo pipefail
repo=${1:?usage: q5-probe.sh <throwaway-repo>}
root=$(cd "$(dirname "$0")/../../.." && pwd)
echo "host pane HERDR_* names: $(env | grep '^HERDR_' | sed 's/=.*//' | tr '\n' ' ')"
exec env BUNDLE_GEMFILE="$root/Gemfile" bundle exec "$root/exe/shotgun" "$repo" -- sh -c '
{ echo "== HERDR env names in sandbox:"; env | grep -i herdr | sed "s/=.*//"; echo "(count: $(env | grep -ci herdr))"
  echo "== extensions dir:"; ls -la /home/dev/.pi/agent/extensions
  echo "== herdr config dir (host path and sandbox path):"; ls -la /home/kjlape/.config/herdr 2>&1 | head -3; ls -la /home/dev/.config/herdr 2>&1 | head -3
  echo "== unix sockets in sandbox:"; find / -xdev -type s 2>/dev/null | head
  echo "== claude/codex hook dirs:"; ls -la /home/dev/.claude /home/dev/.codex 2>&1 | head -8
  echo "== herdr binary:"; command -v herdr || echo "no herdr binary"
} > /workspace/q5.txt 2>&1'
