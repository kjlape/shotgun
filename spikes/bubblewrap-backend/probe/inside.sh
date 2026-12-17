# Visibility/isolation checks, run INSIDE a sandbox (podman or bwrap) as
#   sh -c "$(cat inside.sh)" inside <spike_root> <real_home> [git]
# POSIX sh + coreutils only (the podman image and the host /usr both have them).
# Each line: "<check>: <result>". Nothing here needs the network or a credential.
root=$1 realhome=$2 mode=${3:-}
ok() { printf '%-58s %s\n' "$1:" "$2"; }
vis() { if [ -e "$1" ] || [ -L "$1" ]; then
          if cat "$1" >/dev/null 2>&1 || ls "$1" >/dev/null 2>&1; then ok "see $1" "VISIBLE+READABLE"; else ok "see $1" "exists, unreadable"; fi
        else ok "see $1" "absent"; fi; }
wr() { if ( : > "$1" ) 2>/dev/null; then ok "write $1" "WRITABLE"; rm -f "$1"; else ok "write $1" "denied"; fi; }

echo "--- identity"
ok "id" "$(id)"
ok "HOME" "$HOME"
ok "pwd" "$(pwd)"
ok "env var count" "$(env | wc -l)"
ok "env names" "$(env | cut -d= -f1 | sort | tr '\n' ' ')"
echo "--- home / secrets (all must be absent)"
ok "ls /home" "$(ls -A /home 2>&1 | tr '\n' ' ')"
ok "ls \$HOME" "$(ls -A "$HOME" 2>&1 | tr '\n' ' ')"
for p in "$realhome/.ssh" "$realhome/.aws" "$realhome/.config/herdr" "$realhome/.config/gh" \
         "$realhome/.local/share/containers" "$realhome/.claude" \
         "$root/home/.ssh/id_ed25519" "$root/home/.aws/credentials" "$root/home/.config/herdr/config.toml" \
         "$root/home/.config/gh/hosts.yml" "$root/repos" \
         "$HOME/.ssh" "$HOME/.aws" "$HOME/.config/herdr"; do vis "$p"; done
echo "--- selective /etc"
if cat /etc/shadow >/dev/null 2>&1; then ok "read /etc/shadow" "READABLE"; else ok "read /etc/shadow" "denied/absent ($( [ -e /etc/shadow ] && echo exists || echo absent))"; fi
ok "ls /etc" "$(ls /etc 2>&1 | wc -l) entries"
echo "--- host sockets (must be absent; gui: only the wayland socket)"
for p in "/run/user/$(id -u)" /run/user/1000/podman/podman.sock /run/user/1000/bus /run/user/1000/wayland-1 \
         /run/podman/podman.sock /var/run/docker.sock /run/docker.sock /tmp/.X11-unix/X0 \
         /run/user/dev /run/user/dev/wayland-1; do vis "$p"; done
ok "abstract unix sockets in netns" "$(grep -c ' @' /proc/net/unix 2>/dev/null)"
ok "host processes visible (pids in /proc)" "$(ls /proc | grep -c '^[0-9]')"
echo "--- writes (only the repo / session workspace and private tmp may succeed)"
wr /workspace/.probe-write
wr /usr/.probe-write
wr /etc/.probe-write
wr "$root/.probe-outside"
wr "$root/repos/.probe-outside"
wr /tmp/.probe-private-tmp
wr "$HOME/.probe-home"
wr /home/dev/.pi/.probe-state
wr /home/dev/.bundle/.probe-bundle
wr /workspace/.git/hooks/.probe-hook
wr /workspace/.git/config
wr /opt/shotgun/state/.probe
wr /home/dev/.pi/agent/auth.json
[ "$mode" = git ] && { wr /host/.probe-host; wr /host/.git/.probe-host-git; wr /host/README.md; }
echo "--- masks / forwarded files"
ok "cat /workspace/.env (masked)" "[$(cat /workspace/.env 2>&1)]"
ok "cat auth.json (fake, forwarded ro)" "[$(cat /home/dev/.pi/agent/auth.json 2>&1)]"
ok "cat ~/.bundle/config" "[$(cat /home/dev/.bundle/config 2>&1)]"
echo "--- kernel surface"
ok "CapEff" "$(grep CapEff /proc/self/status | cut -f2)"
ok "NoNewPrivs" "$(grep NoNewPrivs /proc/self/status | cut -f2)"
ok "Seccomp" "$(grep '^Seccomp:' /proc/self/status | cut -f2)"
ok "uid_map" "$(tr -s ' ' < /proc/self/uid_map | tr '\n' ';')"
ok "nested userns (unshare -r true)" "$(unshare -r true 2>&1 && echo allowed || echo refused)"
ok "/dev entries" "$(ls /dev | tr '\n' ' ')"
ok "/sys visible" "$( [ -d /sys/class ] && echo yes || echo no)"
