#!/usr/bin/env bash
# Hand-translated bwrap argv for each shotgun profile, from the podman argvs
# podman-argvs.sh prints for the same probe repos (see findings-probes.md for the
# line-by-line mapping). Prints the argv (one token per line, to stderr) and runs it.
#
#   bwrap-argv.sh <profile> [options] -- <command…>
#   profile: repo | compose | gui | gui-compose | git
#   --net share|pasta|none   share: host netns (--share-net); pasta: bwrap inside a
#                            pasta-made userns+netns (podman's own default network);
#                            none: loopback only. Default: pasta.
#   --workspace <dir>        git profile: the session tree bound rw at /workspace
#   --sessiongit <dir>       git profile: the session-private git dir the worktree's .git
#                            file names, bound rw at its own host path (session state)
#   --hostgit                git profile: ALSO bind the host repo at its own path ro
#                            (what a linked worktree's .git file points at)
#   --hostgit-rw             same, read-write (the widening variant; probe only)
#   --leak-env               do NOT --clearenv (probe: shows what the host env leaks)
#   --no-new-session         drop --new-session (probe: terminal / Ctrl-C behaviour)
#   --no-seccomp             drop the keyring seccomp filter (probe: shows the host-keyring hole)
#   --limits                 run under systemd-run --user --scope with podman's limits
#   --sys                    compose probe only: --ro-bind /sys (podman gives its sandbox a ro /sys)
#   --dry                    print only
# Binds only what the podman argv binds; anything else is a probe-only variant
# named by a flag above. Never binds $HOME, a container socket or PROTECTED_DIRS.
set -euo pipefail
root=${SPIKE_ROOT:-/var/tmp/bwrap-spike-$USER}
fake_home=$root/home
profile=$1; shift
net=pasta workspace= hostgit= leak_env= new_session=1 limits= dry= seccomp=1 sys= sessiongit=
while [ $# -gt 0 ]; do
  case $1 in
    --net) net=$2; shift 2 ;;
    --workspace) workspace=$2; shift 2 ;;
    --sessiongit) sessiongit=$2; shift 2 ;;
    --hostgit) hostgit=ro; shift ;;
    --hostgit-rw) hostgit=rw; shift ;;
    --leak-env) leak_env=1; shift ;;
    --no-new-session) new_session=; shift ;;
    --limits) limits=1; shift ;;
    --no-seccomp) seccomp=; shift ;;
    --dry) dry=1; shift ;;
    --sys) sys=1; shift ;;
    --) shift; break ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ $# -gt 0 ] || set -- sh
repo=$root/repos/$profile
[ "$profile" = git ] || [ -d "$repo" ] || { echo "no repo $repo" >&2; exit 2; }
[ "$profile" = git ] && repo=$root/repos/git

# podman's named volumes → host dirs (shotgun-<slug> state volume)
state=$root/state/$profile
mkdir -p "$state" "$fake_home/.cache/shotgun"
[ -e "$fake_home/.cache/shotgun/empty" ] || { : > "$fake_home/.cache/shotgun/empty"; chmod 0444 "$fake_home/.cache/shotgun/empty"; }  # Paths.mask_source
agent_state=$fake_home/.local/state/shotgun/agent-state/probe-$profile
mkdir -p "$agent_state"

# synthetic passwd/group: the sandbox user is "dev" with HOME /home/dev (the
# image's convention), whatever uid bwrap runs as
synth=$root/etc-synth; mkdir -p "$synth"
uid=$(id -u) gid=$(id -g)
printf 'root:x:0:0::/root:/bin/sh\ndev:x:%s:%s::/home/dev:/bin/bash\nnobody:x:65534:65534::/:/usr/bin/nologin\n' "$uid" "$gid" > "$synth/passwd"
printf 'root:x:0:\ndev:x:%s:\nnobody:x:65534:\n' "$gid" > "$synth/group"

a=(bwrap)
# --- namespaces (podman: rootless userns, own pid/ipc/uts/mount/cgroup ns)
a+=(--unshare-all --die-with-parent)
[ "$net" = none ] || a+=(--share-net)   # share: host netns; pasta: pasta's netns
# pasta's userns maps the host uid to 0; map it back so the sandbox user is not root
[ "$net" = pasta ] && a+=(--uid "$(id -u)" --gid "$(id -g)")
# bwrap applies no seccomp filter of its own; podman's default profile denies the
# kernel keyring syscalls, which otherwise reach the host user's keyring
if [ -n "$seccomp" ]; then
  [ -e "$root/keyring.bpf" ] || python3 "$(dirname "$0")/seccomp-keyring.py" "$root/keyring.bpf"
  a+=(--seccomp 9)   # fd 9 is opened right before bwrap (pasta closes inherited fds)
fi
[ -n "$new_session" ] && a+=(--new-session)   # setsid: blocks TIOCSTI injection into the host tty
# --- environment (podman passes none of the host's)
if [ -z "$leak_env" ]; then
  a+=(--clearenv --setenv PATH /usr/local/bin:/usr/bin --setenv HOME /home/dev --setenv USER dev
      --setenv LANG "${LANG:-C.UTF-8}" --setenv TERM "${TERM:-xterm-256color}")
fi
# --- the "image": the host's /usr, read-only, plus a selective /etc
a+=(--ro-bind /usr /usr
    --symlink usr/bin /bin --symlink usr/bin /sbin --symlink usr/lib /lib --symlink usr/lib /lib64)
for f in /etc/ld.so.cache /etc/ssl /etc/ca-certificates /etc/hosts /etc/nsswitch.conf \
         /etc/localtime /etc/protocols /etc/services; do
  [ -e "$f" ] && a+=(--ro-bind "$f" "$f")
done
a+=(--ro-bind "$synth/passwd" /etc/passwd --ro-bind "$synth/group" /etc/group)
# resolv.conf: the host's points at systemd-resolved on 127.0.0.53, which only the
# host netns has; under pasta, DNS goes to pasta's forwarder (as podman's does)
if [ "$net" = pasta ]; then
  printf 'nameserver 169.254.1.1\n' > "$synth/resolv.conf"
  a+=(--ro-bind "$synth/resolv.conf" /etc/resolv.conf)
else
  a+=(--ro-bind /etc/resolv.conf /etc/resolv.conf)
fi
a+=(--proc /proc --dev /dev --tmpfs /tmp --tmpfs /run --tmpfs /var --dir /var/tmp
    --tmpfs /home --dir /home/dev)
# --- workspace (Launch.workspace_args)
if [ "$profile" = git ]; then
  [ -n "$workspace" ] || { echo "git profile needs --workspace <session tree>" >&2; exit 2; }
  a+=(--ro-bind "$repo" /host --bind "$workspace" /workspace)
  [ -n "$sessiongit" ] && a+=(--bind "$sessiongit" "$sessiongit")
  case $hostgit in
    ro) a+=(--ro-bind "$repo" "$repo") ;;
    rw) a+=(--bind "$repo" "$repo") ;;
  esac
else
  a+=(--bind "$repo" /workspace)
fi
# --- state volume → host dir at /home/dev/.pi
a+=(--bind "$state" /home/dev/.pi)
# --- extra mounts (Paths.mounts + GitDir.guards), options honoured: ro → --ro-bind
if [ "$profile" = repo ]; then a+=(--bind "$fake_home/.bundle" /home/dev/.bundle); fi
if [ "$profile" != git ]; then
  a+=(--bind "$repo/.git" /workspace/.git
      --ro-bind "$repo/.git/hooks" /workspace/.git/hooks
      --ro-bind "$repo/.git/config" /workspace/.git/config)
fi
# --- Harness forwarding (fake auth.json, read-only)
a+=(--ro-bind "$fake_home/.pi/agent/auth.json" /home/dev/.pi/agent/auth.json)
# --- Mask.args (repo profile: .env)
if [ "$profile" = repo ]; then a+=(--ro-bind "$fake_home/.cache/shotgun/empty" /workspace/.env); fi
# --- StateBroker.args
a+=(--ro-bind "$agent_state" /opt/shotgun/state --setenv SHOTGUN_STATE /opt/shotgun/state/shotgun-state)
# --- GUILaunch.gui_args: only the vetted wayland socket, into a private runtime dir
case $profile in gui|gui-compose)
  sock=${XDG_RUNTIME_DIR:-/run/user/$uid}/${WAYLAND_DISPLAY:-wayland-1}
  a+=(--dir /run/user/dev --chmod 0700 /run/user/dev --bind "$sock" /run/user/dev/wayland-1
      --setenv WAYLAND_DISPLAY wayland-1 --setenv XDG_RUNTIME_DIR /run/user/dev) ;;
esac
# --- ComposeLaunch.compose_args: /dev/fuse + /dev/net/tun, a nested engine socket
#     path in the private runtime dir (nothing from the host)
case $profile in compose|gui-compose)
  a+=(--dev-bind /dev/fuse /dev/fuse --dir /dev/net --dev-bind /dev/net/tun /dev/net/tun
      --dir /run/user/dev --setenv DOCKER_HOST unix:/run/user/dev/podman/podman.sock) ;;
esac
# the sandbox root is bwrap's own tmpfs: make it read-only so only real mounts take writes
[ -n "$sys" ] && a+=(--ro-bind /sys /sys)
a+=(--remount-ro / --chdir /workspace -- "$@")

# limits (Limits.args) have no bwrap flag: a transient systemd scope carries them
pre=()
if [ -n "$limits" ]; then
  pre=(systemd-run --user --scope --quiet -p MemoryMax=61G -p MemorySwapMax=0 -p CPUQuota=2400% -p TasksMax=4096)
fi
case $net in
  # podman's pasta parity: no namespace→host port forwarding (-T/-U none), so host
  # loopback-only services stay unreachable; the host is reachable at the mapped
  # guest address (podman's host.containers.internal) for ports bound beyond loopback
  pasta) pre+=(pasta --config-net --quiet -T none -U none --map-guest-addr 169.254.1.2 --dns-forward 169.254.1.1 --) ;;
  share|none) ;;
  *) echo "bad --net $net" >&2; exit 2 ;;
esac

{ printf 'argv:'; printf ' %q' "${pre[@]}" "${a[@]:0:${#a[@]}-$#}"; printf ' <command: %s>\n' "$1"; } >&2
[ -n "$dry" ] && exit 0
if [ -n "$seccomp" ]; then
  exec "${pre[@]}" bash -c 'exec 9<"$0" && exec "$@"' "$root/keyring.bpf" "${a[@]}"
fi
exec "${pre[@]}" "${a[@]}"
