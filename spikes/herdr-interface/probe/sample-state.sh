#!/usr/bin/env bash
# Slice 02 sampler: poll one pane's herdr agent state at 0.5 s while a prompt runs
# and log every transition next to a classification of what the screen shows.
#
# usage: sample-state.sh <pane_id> <seconds> <out.tsv> [prompt]    (prompt optional)
#        sample-state.sh --count <out.tsv>                         (re-read: count transitions)
# env:   SPIKE_SESSION (default shotgun-spike)
#        SPIKE_REPEAT=N  resubmit the prompt every N seconds once the screen is not "working"
#        SPIKE_KEYS="Down Up"  instead of a prompt, send these navigation keys (never Enter)
#                      every 4 s; for menus where no prompt may be typed
# out.tsv columns: t_ms  herdr_state  screen_class  screen_last_line
# screen_class (heuristic, from `agent read --source visible`):
#   working  a spinner/"Working"/"Thinking"/interrupt hint is on screen
#   approval an allow/deny/approve/y-n prompt is on screen (never typed into)
#   menu     numbered login/selection menu
#   prompt   an input box and no activity
#   other
# mismatch = herdr_state=idle with screen_class working|approval|menu, or
#            herdr_state=working with screen_class prompt (counted by --count).
set -uo pipefail
session=${SPIKE_SESSION:-shotgun-spike}
H() { env -u HERDR_PANE_ID -u HERDR_BIN_PATH -u HERDR_ENV -u HERDR_TAB_ID -u HERDR_SOCKET_PATH -u HERDR_WORKSPACE_ID herdr --session "$session" "$@"; }

if [ "${1:-}" = --count ]; then
  awk -F'\t' 'NR>0 && $2!=prev { if (prev!="") t++; prev=$2 }
              ($2=="idle" && $3 ~ /^(working|approval|menu)$/) || ($2=="working" && $3=="prompt") { m++ }
              END { printf "transitions=%d mismatched_rows=%d rows=%d\n", t, m, NR }' "$2"
  exit 0
fi

pane=$1; secs=$2; out=$3; prompt=${4:-}
: > "$out"
classify() { # reads screen on stdin
  local s; s=$(cat)
  if   grep -qiE 'allow|approve|deny|\(y/n\)|\[y/N\]|do you want to' <<<"$s"; then echo approval
  elif grep -qE '^\s*[0-9]\. ' <<<"$s"; then echo menu
  elif grep -qiE 'working|thinking|esc to interrupt|⠋|⠙|⠹|⠸|⠼|⠴|⠦|⠧|⠇|⠏' <<<"$s"; then echo working
  elif grep -qE '─{20}' <<<"$s"; then echo prompt
  else echo other; fi
}
start=$(date +%s%N); prev=""; submitted=0; last_sub=0; cls=""; st=""
while :; do
  now=$(( ($(date +%s%N) - start) / 1000000 ))
  [ $now -gt $((secs*1000)) ] && break
  if [ -n "$prompt" ] && [ $now -ge 1000 ] && { [ $submitted = 0 ] || { [ "${SPIKE_REPEAT:-0}" -gt 0 ] && [ $now -ge $((last_sub + SPIKE_REPEAT*1000)) ] && [ "$cls" != working ] && [ "$st" != working ]; }; }; then
    H agent prompt "$pane" "$prompt" >/dev/null; submitted=1; last_sub=$now
  fi
  if [ -n "${SPIKE_KEYS:-}" ] && [ $((now / 4000)) != "${last_key:-x}" ]; then
    last_key=$((now / 4000)); for k in $SPIKE_KEYS; do H agent send-keys "$pane" "$k" >/dev/null; done
  fi
  st=$(H agent get "$pane" 2>/dev/null | python3 -c 'import sys,json
try: print(json.load(sys.stdin)["result"]["agent"]["agent_status"])
except Exception: print("none")')
  scr=$(H agent read "$pane" --source visible --lines 30 2>/dev/null)
  cls=$(classify <<<"$scr")
  last=$(grep -v '^\s*$' <<<"$scr" | tail -1 | tr '\t' ' ' | cut -c1-80)
  printf '%s\t%s\t%s\t%s\n' "$now" "$st" "$cls" "$last" >> "$out"
  sleep 0.5
done
awk -F'\t' '$2!=p{printf "%s ms: %s\n",$1,$2;p=$2}' "$out"
