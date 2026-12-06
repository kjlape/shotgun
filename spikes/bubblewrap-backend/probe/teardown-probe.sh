#!/usr/bin/env bash
# Q3.4 teardown: SIGKILL the launcher (stand-in for shotgun) and see whether the
# sandboxed process survives. podman's equivalent orphans the container.
here=$(cd "$(dirname "$0")" && pwd)
sandboxed() { pgrep -x sleep -a | awk '$3 == "3771" {print $1}' | tr '\n' ' '; }
for net in pasta none; do
  bash -c "\"$here/bwrap-argv.sh\" repo --net $net -- sleep 3771 2>/dev/null; :" &
  launcher=$!; sleep 2
  echo "net=$net: launcher $launcher, sandboxed sleep: $(sandboxed)"
  kill -9 "$launcher"; sleep 2
  left=$(sandboxed)
  echo "net=$net: after SIGKILL of the launcher, sandboxed sleep left: ${left:-none}"
  [ -n "$left" ] && kill $left
done
