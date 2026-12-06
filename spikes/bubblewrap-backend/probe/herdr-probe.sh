#!/usr/bin/env bash
# Q3.5: in an ISOLATED herdr session (HERDR_* of any enclosing pane unset), run a
# bwrap sandbox whose command is a fake agent named "pi" (a sleeping script; the
# real pi lives under $HOME and is not visible in the sandbox), with and without
# the HERDR_AGENT hint and --new-session, and record what herdr sees.
set -uo pipefail
root=${SPIKE_ROOT:-/var/tmp/bwrap-spike-$USER}
here=$(cd "$(dirname "$0")" && pwd)
H=(env -u HERDR_PANE_ID -u HERDR_BIN_PATH -u HERDR_ENV -u HERDR_TAB_ID -u HERDR_SOCKET_PATH -u HERDR_WORKSPACE_ID herdr --session bwrap-spike)
bin=$root/repos/repo/.spike-bin; mkdir -p "$bin"
printf '#!/bin/sh\necho "pi (fake agent for the bwrap spike)"; printf "> "; exec sleep 600\n' > "$bin/pi"; chmod +x "$bin/pi"
setsid "${H[@]}" server >/dev/null 2>&1 & sleep 2
case_run() { # <label> <command>
  local pane
  pane=$("${H[@]}" workspace create --label "$1" --no-focus 2>/dev/null | jq -r '.. | .pane_id? // empty' | head -1)
  "${H[@]}" pane run "$pane" "$2" >/dev/null; sleep 8
  echo "=== $1"
  echo "command: $2"
  "${H[@]}" pane process-info --pane "$pane" 2>&1 | jq -c '.result.process_info | {fg_pgid: .foreground_process_group_id, foreground: [.foreground_processes[] | {pid, argv0: .argv[0], last_arg: .argv[-1]}]}' 2>/dev/null || true
  "${H[@]}" agent get "$pane" 2>&1 | jq -c '{agent: (.. | .agent? // empty), status: (.. | .agent_status? // empty)}' 2>/dev/null | head -2 || "${H[@]}" agent get "$pane"
  "${H[@]}" pane close "$pane" >/dev/null 2>&1
}
cmd="$here/bwrap-argv.sh repo --net none -- /workspace/.spike-bin/pi 2>/dev/null"
case_run no-hint "$cmd"
case_run hint "HERDR_AGENT=pi $cmd"
case_run no-hint-no-new-session "${cmd/--net none/--net none --no-new-session}"
"${H[@]}" server stop >/dev/null 2>&1
rm -rf "$bin"
