#!/usr/bin/env bash
# Slice 02 driver: start a sandboxed Shotgun session in a new herdr pane, wait
# until the agent is up, submit one prompt, wait for a terminal state, print the
# read-back text as JSON. Uses only documented herdr CLI (workspace create,
# pane run, agent list/get/prompt/read, pane close). Runs ONLY against the
# isolated herdr session $SPIKE_SESSION and ONLY against a repo under $SPIKE_ROOT.
#
# usage: drive.sh [prompt]
# env:   SPIKE_ROOT (default $TMPDIR/herdr-spike)   throwaway repos live here
#        SPIKE_REPO (default r0)                    repo dir name under SPIKE_ROOT
#        SPIKE_AGENT (default pi)                   agent name = HERDR_AGENT hint = argv after --
#        SPIKE_AGENT_ARGS (default pi's cheap model) extra args for the agent
#        SPIKE_SESSION (default shotgun-spike)      herdr named session
#        SPIKE_TIMEOUT (default 120)                seconds to wait for the result
#        SPIKE_KEEP=1                               leave pane and container up
# exit:  0 done/idle after work, 2 blocked (approval prompt: recorded, NOT typed into),
#        3 timeout, 4 agent never recognised/ready, 5 unsafe repo, 130 cancelled
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$here/../../.." && pwd)
root=${SPIKE_ROOT:-${TMPDIR:-/tmp}/herdr-spike}
repo=$root/${SPIKE_REPO:-r0}
agent=${SPIKE_AGENT:-pi}
agent_args=${SPIKE_AGENT_ARGS---model openrouter/deepseek/deepseek-v4-flash}
session=${SPIKE_SESSION:-shotgun-spike}
timeout_s=${SPIKE_TIMEOUT:-120}
prompt=${1:-Write the word ok to a file named ok.txt in the current directory, then reply with the single word done.}

# the default herdr session is the user's live one: refuse it, and strip HERDR_*
# so --session is not overridden by the pane we may be running in
[ "$session" = default ] && { echo "refusing the default herdr session" >&2; exit 5; }
H() { env -u HERDR_PANE_ID -u HERDR_BIN_PATH -u HERDR_ENV -u HERDR_TAB_ID -u HERDR_SOCKET_PATH -u HERDR_WORKSPACE_ID herdr --session "$session" "$@"; }
jget() { python3 -c 'import sys,json
d=json.load(sys.stdin)
for k in sys.argv[1].split("."):
    d=d[k] if isinstance(d,dict) else d[int(k)]
print(d)' "$1"; }

# throwaway-repo guard: must be a git repo directly under $SPIKE_ROOT
case $(realpath "$repo" 2>/dev/null) in "$(realpath "$root")"/*) ;; *) echo "repo $repo is not under $root" >&2; exit 5;; esac
[ -d "$repo/.git" ] || { echo "$repo is not a git repo (run setup.sh)" >&2; exit 5; }
# deterministic start: back to the committed state
git -C "$repo" reset -q --hard && git -C "$repo" clean -fdq -e Containerfile -e .pi-sandbox  # keep setup.sh files

# headless server for the isolated session (no TTY needed); no-op if it is up
H workspace list >/dev/null 2>&1 || { setsid env -u HERDR_PANE_ID -u HERDR_BIN_PATH -u HERDR_ENV -u HERDR_TAB_ID -u HERDR_SOCKET_PATH -u HERDR_WORKSPACE_ID herdr --session "$session" server >/dev/null 2>&1 & sleep 3; }

before=$(podman ps -q | sort)
pane=""
status=""
cleanup() {
  [ "${SPIKE_KEEP:-0}" = 1 ] && return
  [ -n "$pane" ] && H pane close "$pane" >/dev/null 2>&1
  # closing a pane does NOT stop the container (findings Q1); stop ours, found by
  # its bind mount of the throwaway repo, never by name
  for id in $(comm -13 <(echo "$before") <(podman ps -q | sort)); do
    podman inspect "$id" --format '{{range .Mounts}}{{.Source}}
{{end}}' 2>/dev/null | grep -qx "$(realpath "$repo")" && podman stop -t 3 "$id" >/dev/null 2>&1
  done
}
trap 'cleanup' EXIT
trap 'echo "{\"outcome\":\"cancelled\"}"; exit 130' INT TERM

ws=$(H workspace create --label "drive-$agent" --no-focus) || exit 4
pane=$(echo "$ws" | jget result.root_pane.pane_id)
shotgun="env BUNDLE_GEMFILE=$repo_root/Gemfile bundle exec $repo_root/exe/shotgun"
# HERDR_AGENT on the HOST command is what makes herdr recognise the agent (Q1)
H pane run "$pane" "HERDR_AGENT=$agent $shotgun --yolo $repo -- $agent $agent_args" >/dev/null

state() { H agent get "$pane" 2>/dev/null | python3 -c 'import sys,json
try: a=json.load(sys.stdin)["result"]["agent"]; print(a["agent_status"],a["state_change_seq"])
except Exception: print("none 0")'; }

# 1. wait for the agent to be recognised and idle (up to 90 s)
ready=0
for _ in $(seq 1 45); do
  read -r st seq < <(state)
  [ "$st" = idle ] && { ready=1; break; }
  [ "$st" = blocked ] && break
  sleep 2
done
if [ $ready != 1 ]; then
  screen=$(H agent read "$pane" --lines 25 2>/dev/null)
  python3 -c 'import json,sys;print(json.dumps({"outcome":"not_ready","status":sys.argv[1],"screen":sys.argv[2]}))' "$st" "$screen"
  [ "$st" = blocked ] && exit 2
  exit 4
fi
sleep 1; read -r st seq0 < <(state)

# 1b. never type into a screen we do not recognise as an agent prompt. herdr says
# "idle" for a login menu or an approval dialog too (findings Q1/Q3), so the
# state alone is not enough: look at the screen and record, do not type.
screen=$(H agent read "$pane" --source visible --lines 30 2>/dev/null)
if grep -qiE 'allow|approve|deny|\(y/n\)|\[y/N\]|do you want to|sign in|log ?in|select .*method|choose how|^\s*[0-9]\. ' <<<"$screen"; then
  python3 -c 'import json,sys;print(json.dumps({"outcome":"unrecognised_prompt","note":"herdr state was idle; nothing was typed","screen":sys.argv[1]},ensure_ascii=False))' "$screen"
  exit 2
fi

# 2. submit (no --wait: --wait can return on the pre-work idle, see findings Q2)
H agent prompt "$pane" "$prompt" >/dev/null || exit 4

# 3. wait for a state AFTER the submit: done (unfocused pane finished), idle
# (focused pane finished, or a fallback blip) or blocked. We type nothing more.
deadline=$((SECONDS + timeout_s)); saw_working=0; outcome=timeout
while [ $SECONDS -lt $deadline ]; do
  read -r st seq < <(state)
  [ "$st" = working ] && saw_working=1
  if [ "$st" = blocked ]; then outcome=blocked; break; fi
  if [ "$seq" != "$seq0" ] && { [ "$st" = done ] || { [ "$st" = idle ] && [ $saw_working = 1 ]; }; }; then outcome=$st; break; fi
  sleep 1
done

# 4. read back; ground truth is the repo, not the state
text=$(H agent read "$pane" --lines 15 2>/dev/null | grep -v '^─*$')
files=$(git -C "$repo" status --short | tr '\n' ';')
python3 -c 'import json,sys;print(json.dumps({"outcome":sys.argv[1],"saw_working":sys.argv[2]=="1","repo_changes":sys.argv[3],"read_back":sys.argv[4]}, indent=1, ensure_ascii=False))' "$outcome" "$saw_working" "$files" "$text"
case $outcome in done|idle) exit 0;; blocked) exit 2;; *) exit 3;; esac
