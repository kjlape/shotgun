#!/usr/bin/env bash
# Q4: backend selection plumbing, against today's (unchanged) CLI.
#  1. `--backend bwrap` today: not a known flag, so it is taken as the repo
#  2. a .pi-sandbox `backend` key is refused as unknown (no repo-side selection)
#  3. the parse is a one-entry addition: q4-flags.rb adds --backend (VALUE_FLAGS)
#     and --allow-backends (LIST_FLAGS) IN MEMORY ONLY and runs take_flags
#  4. availability: bwrap --version, unprivileged userns
set -uo pipefail
root=${SPIKE_ROOT:-/var/tmp/bwrap-spike-$USER}
here=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$here/../../.." && pwd)
run() { printf '\n$ %s\n' "$*"; "$@"; echo "exit $?"; }

run env SHOTGUN_NO_LAUNCH=1 "$here/shotgun.sh" --backend bwrap "$root/repos/repo"

bk=$root/repos/backend-key
if [ ! -d "$bk/.git" ]; then
  mkdir -p "$bk"; git -C "$bk" init -q --template=
  printf 'backend = "bwrap"\n' > "$bk/.pi-sandbox"
  git -C "$bk" add -A; git -C "$bk" -c user.name=spike -c user.email=spike@example.invalid commit -qm init
fi
printf '\n$ cat %s/.pi-sandbox\n' "$bk"; cat "$bk/.pi-sandbox"
run env SHOTGUN_NO_LAUNCH=1 "$here/shotgun.sh" --yolo "$bk"

printf '\n$ ruby q4-flags.rb   # in-memory flag table extension, nothing launched\n'
(cd /tmp && BUNDLE_GEMFILE="$repo_root/Gemfile" bundle exec ruby "$here/q4-flags.rb")

run bwrap --version
printf '\n$ cat /proc/sys/kernel/unprivileged_userns_clone  (Debian/Ubuntu-era knob; absent on mainline)\n'
cat /proc/sys/kernel/unprivileged_userns_clone 2>&1
printf '$ cat /proc/sys/user/max_user_namespaces\n'; cat /proc/sys/user/max_user_namespaces
printf '$ cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns  (Ubuntu 24.04+)\n'
cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>&1
run bwrap --unshare-user --ro-bind /usr /usr --symlink usr/lib /lib64 --symlink usr/bin /bin -- /usr/bin/true
