require_relative "error"
require "open3"

# Read-only check for uncommitted work in an ended session's clone, run
# before `shotgun deliver` lands anything.
#
# The clone's git dir is agent-written, so a plain `git -C <clone> status`
# would run its core.fsmonitor, clean/process filters, includes and
# core.worktree redirects on the host. Instead, one application-owned script
# builds a disposable git dir in a temp directory, copies into it only inert
# metadata (HEAD, refs, packed-refs, index and split-index files,
# info/exclude, info/attributes) as regular-file data, borrows the clone's
# objects through an alternates line, and writes its own config. The clone's
# config is only read as data (`git config --file … --no-includes`) for a
# small allowlist of settings that change how files compare; anything that
# would change ignore or normalization rules in a way that can't be honored
# safely (includes, filters, attributes/excludes files, config.worktree,
# unknown extensions, assume-unchanged/skip-worktree index flags) is an
# inspection error, never a clean result.
#
# Git runs under `env -i` with system/global config and attributes off, an
# explicit GIT_DIR and GIT_WORK_TREE (no discovery inside the clone), no
# protocols or lazy fetches, no optional index writes and stdin closed. The
# temp dir is made and removed inside the same `wrap` invocation, because
# only podman's user namespace can read a rootless volume.
class Shotgun::WorkspaceStatus
  # @param clone [String] the session volume's mountpoint; the caller must
  #   have run Deliver.check_clone on it with the same wrap first, so its git
  #   dir has no symlinks, commondir or alternates redirects
  # @param wrap [Array<String>] command prefix that can read the clone
  #   (Deliver::UNSHARE for a real volume; [] for a plain directory)
  # @return [Boolean] true when the top-level work tree or index holds
  #   staged, unstaged, deleted, conflicted or non-ignored untracked changes
  # @raise [Shotgun::Error] when the check can't run or can't be trusted:
  #   missing git or wrapper, unreadable or special metadata files, a
  #   corrupt index, unsupported config, or any unexpected output
  def self.dirty?(clone, wrap: [])
    out, err, status = Open3.capture3(*wrap, "sh", "-c", SCRIPT, "shotgun-status", clone, stdin_data: "")
    unless status.success?
      raise Shotgun::Error, "cannot check the workspace for uncommitted changes: #{printable(err)}"
    end

    case out
    when "clean\n" then false
    when "dirty\n" then true
    else raise Shotgun::Error, "cannot check the workspace for uncommitted changes: unexpected output #{printable(out).inspect}"
    end
  rescue Errno::ENOENT, Errno::EACCES => e
    raise Shotgun::Error, "cannot check the workspace for uncommitted changes: #{e.message}"
  end

  # Git's messages can quote agent-written file names; keep terminal control
  # sequences out of the user's terminal.
  def self.printable(text) = text.strip.gsub(/[[:cntrl:]]/, "?")
  private_class_method :printable

  # $1: the clone's work tree. Prints "clean" or "dirty"; anything else exits
  # nonzero with a reason on stderr. Only $t (our temp dir) is ever written.
  SCRIPT = <<~'SH'
    set -u
    clone=$1
    g=$clone/.git
    fail() { printf '%s\n' "$*" >&2; exit 3; }
    case $clone in
      /*) ;;
      *) fail "workspace path is not absolute" ;;
    esac
    case $clone in *'
    '*) fail "workspace path contains a newline" ;; esac

    t=$(mktemp -d "${TMPDIR:-/tmp}/shotgun-status.XXXXXX") || fail "cannot create a temporary directory"
    trap 'rm -rf "$t"' EXIT
    trap 'exit 4' HUP INT TERM
    d=$t/git
    mkdir "$d" "$d/objects" "$d/objects/info" "$d/info" "$t/home" || fail "cannot create a temporary git dir"
    printf 'ref: refs/heads/shotgun-status\n' >"$d/HEAD"
    : >"$d/config"
    cd "$t" || fail "cannot enter the temporary directory"

    # every git call: no inherited GIT_* or config, explicit dirs, no network
    run() {
      env -i PATH="$PATH" LC_ALL=C HOME="$t/home" XDG_CONFIG_HOME="$t/home" \
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1 \
        GIT_DIR="$d" GIT_WORK_TREE="$clone" GIT_OPTIONAL_LOCKS=0 \
        GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 GIT_ALLOW_PROTOCOL= \
        GIT_PROTOCOL_FROM_USER=0 GIT_TERMINAL_PROMPT=0 \
        git "$@" </dev/null
    }

    # copies regular-file data only: a FIFO or device could stall or redirect
    # the reader, and Deliver.check_clone already refused symlinks. The copy
    # keeps the original's mtime: git trusts an entry's stat data only when it
    # is older than the index file, so a fresh mtime would hide a same-size
    # edit made in the tick the clone's index was written.
    copy() {
      if [ -L "$1" ]; then fail "${1#"$g"/} is a symlink"; fi
      [ -e "$1" ] || return 0
      [ -f "$1" ] || fail "${1#"$g"/} is not a regular file"
      cat <"$1" >"$2" || fail "cannot read ${1#"$g"/}"
      touch -r "$1" "$2" || fail "cannot copy the timestamp of ${1#"$g"/}"
    }

    [ -d "$g" ] && [ ! -L "$g" ] || fail ".git is not a directory"
    [ -d "$g/objects" ] && [ ! -L "$g/objects" ] || fail ".git/objects is not a directory"
    [ -f "$g/HEAD" ] && [ ! -L "$g/HEAD" ] || fail ".git/HEAD is not a regular file"
    if [ -e "$g/config.worktree" ] || [ -L "$g/config.worktree" ]; then
      fail "config.worktree is not supported"
    fi

    # the clone's config, read as data only
    copy "$g/config" "$t/clone-config"
    [ -e "$t/clone-config" ] || : >"$t/clone-config"
    cfg() { run config --file "$t/clone-config" --no-includes "$@"; }
    getcfg() { # key [type]; sets $val, returns 1 when unset, fails when invalid
      if [ $# -gt 1 ]; then
        val=$(cfg --type="$2" --get "$1" 2>"$t/err")
      else
        val=$(cfg --get "$1" 2>"$t/err")
      fi
      case $? in
        0) return 0 ;;
        1) return 1 ;;
        *) fail "invalid $1 in .git/config: $(cat "$t/err")" ;;
      esac
    }
    cfg --name-only --get-regexp '^(include|includeif|filter)\.|^core\.(attributesfile|excludesfile)$' >"$t/bad" 2>"$t/err"
    case $? in
      0) fail "unsupported .git/config setting: $(head -n 1 "$t/bad")" ;;
      1) ;;
      *) fail "cannot read .git/config: $(cat "$t/err")" ;;
    esac

    version=0
    if getcfg core.repositoryformatversion int; then version=$val; fi
    case $version in 0|1) ;; *) fail "unsupported repository format version $version" ;; esac
    cfg --name-only --get-regexp '^extensions\.' >"$t/ext" 2>"$t/err"
    case $? in 0|1) ;; *) fail "cannot read .git/config: $(cat "$t/err")" ;; esac
    while IFS= read -r ext; do
      case $ext in
        extensions.objectformat|extensions.refstorage) ;;
        *) fail "unsupported repository extension $ext" ;;
      esac
    done <"$t/ext"
    format=sha1
    if getcfg extensions.objectformat; then format=$val; fi
    case $format in sha1|sha256) ;; *) fail "unsupported object format $format" ;; esac
    refs=files
    if getcfg extensions.refstorage; then refs=$val; fi
    [ "$refs" = files ] || fail "unsupported ref storage $refs"

    {
      printf '[core]\n\trepositoryformatversion = 1\n\tbare = false\n'
      printf '\tfsmonitor = false\n\tuntrackedCache = false\n\thooksPath = /dev/null\n'
      printf '\tuseReplaceRefs = false\n\tlogAllRefUpdates = false\n'
      for k in filemode symlinks ignorecase; do
        if getcfg "core.$k" bool; then printf '\t%s = %s\n' "$k" "$val"; fi
      done
      if getcfg core.autocrlf; then
        [ "$val" = input ] || getcfg core.autocrlf bool
        printf '\tautocrlf = %s\n' "$val"
      fi
      if getcfg core.eol; then
        case $val in lf|crlf|native) printf '\teol = %s\n' "$val" ;; *) fail "invalid core.eol" ;; esac
      fi
      if getcfg core.safecrlf; then
        [ "$val" = warn ] || getcfg core.safecrlf bool
        printf '\tsafecrlf = %s\n' "$val"
      fi
      printf '[extensions]\n\tobjectformat = %s\n' "$format"
      printf '[gc]\n\tauto = 0\n[protocol]\n\tallow = never\n'
    } >"$t/config" || exit 3
    mv "$t/config" "$d/config" || fail "cannot write the temporary config"

    # inert metadata: HEAD, refs, index (and split-index), local excludes
    copy "$g/HEAD" "$d/HEAD"
    if [ -e "$g/refs" ]; then
      [ -d "$g/refs" ] && [ ! -L "$g/refs" ] || fail ".git/refs is not a directory"
      special=$(find "$g/refs" ! -type d ! -type f -print | head -n 1)
      [ -z "$special" ] || fail "${special#"$g"/} is not a regular file"
      cp -R "$g/refs" "$d/refs" || fail "cannot read .git/refs"
    else
      mkdir "$d/refs"
    fi
    copy "$g/packed-refs" "$d/packed-refs"
    copy "$g/index" "$d/index"
    for f in "$g"/sharedindex.*; do
      if [ -e "$f" ] || [ -L "$f" ]; then copy "$f" "$d/${f##*/}"; fi
    done
    copy "$g/info/exclude" "$d/info/exclude"
    copy "$g/info/attributes" "$d/info/attributes"
    printf '%s\n' "$g/objects" >"$d/objects/info/alternates"

    # assume-unchanged (lowercase tag) and skip-worktree (S) entries hide
    # work tree edits from status; paths are C-quoted, one per line
    run ls-files -v >"$t/ls" 2>"$t/err" || fail "git ls-files failed: $(cat "$t/err")"
    if cut -c1 "$t/ls" | grep -q '[a-zS]'; then
      fail "index marks files assume-unchanged or skip-worktree"
    fi

    # top level only: submodules are neither entered nor configured
    run status --porcelain=v2 -z --untracked-files=normal --ignored=no \
      --ignore-submodules=all --no-renames >"$t/status" 2>"$t/err" || fail "git status failed: $(cat "$t/err")"
    if [ -s "$t/status" ]; then echo dirty; exit 0; fi

    # status --ignore-submodules=all also hides staged gitlink changes
    run diff-index --cached --quiet --no-ext-diff --no-textconv --ignore-submodules=none HEAD -- 2>"$t/err"
    case $? in
      0) echo clean ;;
      1) echo dirty ;;
      *) fail "git diff-index failed: $(cat "$t/err")" ;;
    esac
  SH
end
