#!/bin/sh
# Compose profiles set DOCKER_HOST to the in-sandbox socket. The podman CLI
# (and podman-compose) needs no daemon, but tools that speak the Docker API
# (docker-compose v2, testcontainers, Docker SDKs) connect to DOCKER_HOST, so
# serve the nested engine's API there before handing off to the command.
case "${DOCKER_HOST:-}" in
  unix:*)
    sock="${DOCKER_HOST#unix:}"
    while [ "${sock#//}" != "$sock" ]; do sock="${sock#/}"; done # unix:///x → /x
    mkdir -p "$(dirname "$sock")"
    podman system service --time=0 "unix://$sock" >/tmp/podman-service.log 2>&1 &
    i=0
    while [ ! -S "$sock" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    [ -S "$sock" ] || echo "shotgun: nested podman service did not start (see /tmp/podman-service.log)" >&2
    ;;
esac
exec "$@"
