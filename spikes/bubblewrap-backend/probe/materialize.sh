#!/usr/bin/env bash
# Host-side session-tree materializer, pi-cowboy pattern (00-scope.md "Session
# state mechanism"), clean-parent and fallback paths only.
#
#   materialize.sh linked  <repo> <id> <dest>   git worktree of the HOST repo
#       (pi-cowboy literal): dest/ is a linked worktree whose .git file points
#       into <repo>/.git/worktrees/<id>.
#   materialize.sh private <repo> <id> <dest>   git worktree of a SESSION-PRIVATE
#       git dir: dest/.git is a bare clone of <repo> (objects copied, reflinked
#       when possible, never hardlinked), dest/tree is its linked worktree on
#       shotgun/<id>. Nothing under <repo> is written.
#   materialize.sh clone   <repo> <id> <dest>   NOT a worktree: dest/ is a plain
#       private clone (dest/.git a real git dir), seeded the same way. The layout
#       today's Deliver/WorkspaceStatus/check_clone already accept.
#
# All: --no-checkout, a reflink probe in the new tree, then either reflink-seed
# every top-level entry of the (clean) parent except .git — ignored paths like
# node_modules/ included — and `git reset -q` (mixed) to fill the index, or the
# fallback `git reset -q --hard HEAD` (tracked files only). Then verify tracked,
# untracked and ignored path lists against the parent and fail loudly on mismatch.
set -euo pipefail
mode=$1 repo=$(realpath "$2") id=$3 dest=$4
branch=shotgun/$id
base=$(git -C "$repo" rev-parse HEAD)
[ -z "$(git -C "$repo" status --porcelain)" ] || { echo "parent dirty: only the clean path is probed" >&2; exit 2; }

case $mode in
  linked)
    tree=$dest
    git -C "$repo" worktree add -q --no-checkout -b "$branch" "$tree" "$base"
    ;;
  private)
    tree=$dest/tree
    mkdir -p "$dest"
    # objects: reflink copy when the fs can, else a full copy; never hardlinks
    # (a hardlinked object is the host's inode, which the same-uid agent can chmod and rewrite)
    git clone -q --bare --no-hardlinks "$repo" "$dest/.git"
    git --git-dir="$dest/.git" remote remove origin   # no path back to the host repo
    git --git-dir="$dest/.git" branch -q "$branch" "$base"
    git --git-dir="$dest/.git" symbolic-ref HEAD "refs/heads/$branch"   # what Deliver fetches
    git --git-dir="$dest/.git" worktree add -q --no-checkout "$tree" "$branch" 2>/dev/null \
      || git --git-dir="$dest/.git" worktree add -q -f --no-checkout "$tree" "$branch"
    # identity, as Session.setup_command sets it (values from host git config, never a mount)
    git --git-dir="$dest/.git" config user.name "$(git -C "$repo" config user.name || echo 'Shotgun Agent')"
    git --git-dir="$dest/.git" config user.email "$(git -C "$repo" config user.email || echo 'agent@shotgun.invalid')"
    ;;
  clone)
    tree=$dest
    git clone -q --no-checkout --no-hardlinks "$repo" "$tree"
    git -C "$tree" remote remove origin
    git -C "$tree" branch -q "$branch" "$base"
    git -C "$tree" symbolic-ref HEAD "refs/heads/$branch"   # no checkout: seeding fills the tree
    git -C "$tree" config user.name "$(git -C "$repo" config user.name || echo 'Shotgun Agent')"
    git -C "$tree" config user.email "$(git -C "$repo" config user.email || echo 'agent@shotgun.invalid')"
    ;;
  *) echo "mode: linked|private|clone" >&2; exit 2 ;;
esac

# reflink probe: scratch file in the new tree, clone it, clean up
probe=$tree/.shotgun-reflink-probe
head -c 4096 /dev/urandom > "$probe"
if cp --reflink=always "$probe" "$probe.clone" 2>/dev/null; then reflink=yes; else reflink=no; fi
rm -f "$probe" "$probe.clone"
echo "reflink: $reflink ($(stat -f -c %T "$tree"))"

if [ "$reflink" = yes ]; then
  while IFS= read -r -d '' entry; do
    name=${entry#"$repo"/}
    [ "$name" = .git ] && continue
    cp -P --reflink=always -R "$entry" "$tree/"
  done < <(find "$repo" -mindepth 1 -maxdepth 1 -print0)
  git -C "$tree" reset -q          # mixed: index from HEAD, seeded files untouched
  echo "seeded: reflink clone of every top-level entry (ignored paths included)"
else
  git -C "$tree" reset -q --hard HEAD
  echo "seeded: fallback checkout of HEAD (tracked files only; ignored paths NOT seeded)"
fi

# verify: same tracked/untracked/ignored path lists as the parent
lists() { git -C "$1" ls-files -z; printf '\n--others--\n'; git -C "$1" ls-files -z --others --exclude-standard
          printf '\n--ignored--\n'; git -C "$1" ls-files -z --others --ignored --exclude-standard --directory; }
if diff <(lists "$repo") <(lists "$tree") >/dev/null; then
  echo "verify: path lists match the parent"
else
  echo "verify: MISMATCH against the parent:"; diff <(lists "$repo" | tr '\0' '\n') <(lists "$tree" | tr '\0' '\n') || true
  [ "$reflink" = yes ] && exit 1
fi
git -C "$tree" status --short --branch
echo "tree: $tree"
