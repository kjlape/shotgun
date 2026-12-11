#!/usr/bin/env bash
# Idempotent setup for the bubblewrap-backend spike (Q2-Q4 probes).
# Creates, under $SPIKE_ROOT (default /var/tmp/bwrap-spike-$USER, which is btrfs
# on the spike host so the reflink fast path can be exercised; /tmp is tmpfs):
#   home/        a FAKE $HOME: fake ssh key, fake aws creds, fake herdr config,
#                fake ~/.pi/agent/auth.json, a whitelistable ~/.bundle. Every
#                shotgun run in the probes uses HOME=$SPIKE_ROOT/home, so no
#                real credential, session record or approval is ever touched.
#   repos/repo         profile repo   (.env secret to mask, ~/.bundle whitelisted)
#   repos/compose      profile compose (compose.yml)
#   repos/gui          profile gui    (app.desktop)
#   repos/gui-compose  profile gui-compose
#   repos/git          profile repo, git = true, an ignored node_modules/ to seed
#   state/             host dirs standing in for podman's named state volumes
# Touches nothing outside $SPIKE_ROOT. Prints the environment to export.
set -euo pipefail

root=${SPIKE_ROOT:-/var/tmp/bwrap-spike-$USER}
home=$root/home
repos=$root/repos
mkdir -p "$home" "$repos" "$root/state" "$root/sessions"

# fake secrets: the probes assert these are NOT visible in the sandbox
mkdir -p "$home/.ssh" "$home/.aws" "$home/.config/herdr" "$home/.config/gh" \
         "$home/.pi/agent" "$home/.bundle" "$home/.local/share/containers"
printf 'FAKE-SSH-KEY-do-not-use\n' > "$home/.ssh/id_ed25519"
printf '[default]\naws_access_key_id = FAKEAKIA\n' > "$home/.aws/credentials"
printf 'FAKE-HERDR-CONFIG\n' > "$home/.config/herdr/config.toml"
printf 'FAKE-GH-TOKEN\n' > "$home/.config/gh/hosts.yml"
printf '{"fake":"auth"}\n' > "$home/.pi/agent/auth.json"
printf 'BUNDLE_JOBS: "4"\n' > "$home/.bundle/config"
printf '[user]\n\tname = Spike Probe\n\temail = spike@example.invalid\n' > "$home/.gitconfig"

commit() { git -C "$1" -c user.name=spike -c user.email=spike@example.invalid commit -q -m "$2"; }

make_repo() { # <name> <setup-fn>
  local dir=$repos/$1
  [ -d "$dir/.git" ] && return 0
  mkdir -p "$dir"
  # empty template: the host git template (hooks) must not leak into probe repos
  git -C "$dir" init -q --template= -b main
  printf '# throwaway repo for the bwrap spike (%s)\n' "$1" > "$dir/README.md"
  "$2" "$dir"
  git -C "$dir" add -A
  commit "$dir" "initial commit"
}

repo_files() {
  printf 'SECRET=fake-dotenv-secret\n' > "$1/.env"
  printf '.env\n' > "$1/.gitignore"
  printf 'paths = ["~/.bundle"]\n' > "$1/.pi-sandbox"
}
compose_files() { printf 'services:\n  web:\n    image: busybox\n' > "$1/compose.yml"; }
gui_files() { printf '[Desktop Entry]\nName=probe\nExec=true\nType=Application\n' > "$1/app.desktop"; }
guicompose_files() { compose_files "$1"; gui_files "$1"; }
git_files() {
  printf 'git = true\n' > "$1/.pi-sandbox"
  printf 'node_modules/\n' > "$1/.gitignore"
  mkdir -p "$1/node_modules/leftpad"
  printf 'module.exports = s => s\n' > "$1/node_modules/leftpad/index.js"
  printf 'console.log("hi")\n' > "$1/index.js"
}

make_repo repo repo_files
make_repo compose compose_files
make_repo gui gui_files
make_repo gui-compose guicompose_files
make_repo git git_files

cat <<TXT
export SPIKE_ROOT=$root
export HOME=$home   # fake home for every shotgun call in the probes
repos under $repos
TXT
