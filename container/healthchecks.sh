#!/bin/sh
# Runs nested containers' healthchecks on their own intervals. Podman leaves
# that to systemd timers and the sandbox has no systemd, so without this every
# container with a healthcheck stays "starting" and anything waiting for
# healthy (compose's `condition: service_healthy`) hangs. The entrypoint
# starts this beside the nested engine; it dies with the sandbox.
#
# Only the timing lives here: `podman healthcheck run` itself applies the
# container's timeout, retries and start period, and records the result.

# Is container $1 still running under the conmon (podman's per-container
# monitor) with pid $2? The pid file outlives conmon, pids get reused, and a
# dead conmon stays a zombie when the sandbox's pid 1 doesn't reap, so look
# for the container's id in conmon's command line (empty for a zombie).
running() {
  cmdline=
  { IFS= read -r cmdline <"/proc/$2/cmdline"; } 2>/dev/null
  case $cmdline in *conmon*"$1"*) return 0 ;; esac
  return 1
}

# Checks container $1 until the conmon $2 is gone. One of these runs per
# container, so a slow check delays only its own container's next one.
watch() {
  set -f # the spec's JSON is split into words below; never glob it
  id=$1 conmon=$2
  # conmon exists a moment before its container runs, and podman may be busy
  while :; do
    running "$id" "$conmon" || return
    spec=$(podman inspect --type container --format "$SPEC" "$id") && case $spec in "running "*) break ;; esac
    sleep 1
  done
  # shellcheck disable=SC2086
  set -- $spec # running, interval ns, startup interval ns, test
  case "$2 ${4:-}" in "0 "* | *'["NONE"'*) return ;; esac
  # whole seconds, rounded up
  interval=$((($2 + 999999999) / 1000000000)) startup=$((($3 + 999999999) / 1000000000))
  while running "$id" "$conmon"; do
    # a startup check (--health-startup-cmd) has its own interval until it passes
    case $startup:$(podman healthcheck run "$id") in
      [1-9]*:starting) sleep "$startup" ;;
      *) sleep "$interval" ;;
    esac
  done
}

# (%d: a Go duration otherwise prints as "1m30s")
SPEC='{{.State.Status}} {{with .Config.Healthcheck}}{{printf "%d" .Interval}}{{else}}0{{end}} '
SPEC="$SPEC"'{{with .Config.StartupHealthCheck}}{{printf "%d" .Interval}}{{else}}0{{end}} '
SPEC="$SPEC"'{{with .Config.Healthcheck}}{{json .Test}}{{end}}'

until runroot=$(podman info --format '{{.Store.RunRoot}}') && [ -n "$runroot" ]; do sleep 5; done

# Every second, find newly started containers through podman's pid files
# rather than `podman ps`: it costs no process and takes no podman lock, so
# an idle sandbox pays one `sleep` a second. A restart is a new conmon pid.
seen=
while :; do
  now=
  for file in "$runroot"/*-containers/*/userdata/conmon.pid; do
    pid=
    { read -r pid <"$file"; } 2>/dev/null
    id=${file%/userdata/conmon.pid}
    id=${id##*/}
    running "$id" "$pid" || continue
    now="$now $id:$pid"
    case "$seen " in *" $id:$pid "*) ;; *) watch "$id" "$pid" & ;; esac
  done
  seen=$now
  sleep 1
done
