require_relative "error"
require_relative "images"
require_relative "override"
require_relative "paths"
require "fileutils"
require "securerandom"
require "toml-rb"

class Shotgun::Scaffold
  # Where the scaffolded Containerfile lands unless the CLI's --file says
  # otherwise. Inside the repo (it is the build grant), out of the way of
  # top-level tooling that scans for Containerfiles.
  DEFAULT_REL_PATH = "sandbox/Containerfile"

  # Every one-line spelling of an empty image/containerfile value that TOML
  # allows: the key may be bare, double-quoted or single-quoted (TOML's three
  # key forms), the value an empty basic (`""`), literal (`''`) or single-line
  # multi-line (`""""""`, `''''''`) string, with any spacing around `=` and an
  # optional trailing comment. Every one of these loads as *unset*
  # (Override.string_key) yet still owns the key name, so appending a second
  # one would be a TOML duplicate key.
  EMPTY_KEY_LINE = /\A
                   (?<indent>[ \t]*)
                   (?<key>"image"|"containerfile"|'image'|'containerfile'|image|containerfile)
                   (?<eq>[ \t]*=[ \t]*)
                   (?<empty>"{6}|'{6}|"{2}|'{2})
                   (?<tail>[ \t]*(?:\#[^\n]*)?)
                   \z/x

  # The default image's companion files, transcribed verbatim from container/
  # (the launcher's nested-engine storage and network config, the entrypoint
  # compose mode starts the nested engine through, and the healthcheck
  # scheduler the entrypoint starts). A scaffold must
  # be one self-contained file — the repo has no container/ to COPY from — so
  # the template embeds their exact bytes in RUN commands instead. Keep these
  # in sync with container/; the unit test pins them to it.
  STORAGE_CONF = <<-'CONF'
# Nested-engine storage: vfs works inside the sandbox without overlay mounts.
[storage]
driver = "vfs"
runroot = "/run/user/dev/containers/run"
graphroot = "/home/dev/.local/share/containers/storage"

[storage.options]
# no overlay options — vfs only
CONF

  CONTAINERS_CONF = <<-'CONF'
# Nested-engine networking: pasta hangs inside a nested userns; use slirp4netns.
[network]
default_rootless_network_cmd = "slirp4netns"

[containers]
# /proc masking is disabled by the launcher (--security-opt unmask=all), so
# nested containers can mount fresh /proc instances; keep the default sysctls
# off since some are not settable in the sandbox's user namespace
default_sysctls = []
# Nested containers are the first the sandbox's OOM killer takes, before the
# agent (docs/profiles.md, Resource limits). The agent keeps the score it
# started with; raising a score needs no privilege, so this works rootless.
# Same value as Limits::TOOL_OOM_SCORE_ADJ, the agent's shell-run tools'.
oom_score_adj = 1000
CONF

  ENTRYPOINT_SH = <<-'CONF'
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
    # Nested containers' healthchecks (see the script). Off the terminal and in
    # its own session, so neither its output nor the terminal's signals cross.
    # Each check orphans a conmon process, and most agents, as pid 1, never
    # reap, so catatonit (podman's init) adopts them: otherwise one zombie per
    # check would use up the pids limit.
    if command -v shotgun-healthchecks >/dev/null; then
      init=
      command -v catatonit >/dev/null && init="catatonit --"
      setsid $init shotgun-healthchecks </dev/null >/dev/null 2>&1 &
    fi
    ;;
esac
exec "$@"
CONF

  HEALTHCHECKS_SH = <<-'CONF'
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
CONF

  HEALTHCHECKS_PATH = "/usr/local/bin/shotgun-healthchecks"

  # One base64-wrapped `echo | base64 -d > path` per embedded file: byte-exact
  # with no shell-quoting minefield (the files carry $, quotes and UTF-8), and
  # alpine's busybox base64 decodes it out of the box. The blobs are plumbing,
  # not a customization point — the comment above the RUN says so, because
  # they also show up verbatim on the approval prompt.
  def self.embedded(content, path)
    "echo '#{[content].pack("m0")}' | base64 -d > #{path}"
  end
  private_class_method :embedded

  # The scaffolded recipe: the default image's recipe with the companion-file
  # COPYs replaced by embedded RUN commands and comment markers at the parts
  # worth customizing (the apk/npm package lists, an app stack, other agents). The image contract's values
  # come from Images' constants — the scaffold passes the contract by
  # construction and never duplicates the numbers. Frozen: scaffolds must be
  # reproducible, and any change here has to re-earn the build proof.
  TEMPLATE = <<~CONT
    # Generated by `shotgun scaffold`: the default agent image's recipe, ready
    # to customize. Edit the marked sections, then run `shotgun` — the
    # first launch asks you to approve and build this file. Everything else
    # keeps the launcher working: user dev (uid/gid #{Shotgun::Images::UID}),
    # WORKDIR #{Shotgun::Images::WORKDIR}, and the entrypoint. Do not remove
    # or change those.
    FROM docker.io/library/alpine:3.24

    # --- customize: apk packages — add or remove entries (keep --no-cache) -----
    RUN apk add --no-cache \\
          podman podman-docker podman-compose \\
          fuse3 shadow curl bash slirp4netns git iptables \\
          nodejs npm ripgrep fd openssh-keygen

    # the agent. pi has no permission prompts at all — the sandbox is the policy,
    # which is what the launcher's "approvals: off" promises.
    ARG PI_VERSION=0.87.1
    RUN npm install -g --ignore-scripts @earendil-works/pi-coding-agent@${PI_VERSION} \\
     && npm cache clean --force

    # --- customize: npm packages — add global installs for your project --------
    # RUN npm install -g --ignore-scripts <packages> \\
    #  && npm cache clean --force

    # --- customize: your app's stack — e.g. a Rails app ------------------------
    # A Ruby base in place of the FROM above, native gem build deps (pg,
    # nokogiri, psych), a browser for system tests, and the app's database and
    # cache as servers in the image, so the app stays on the repo profile
    # (docs/services.md in shotgun's repo; its
    # test/fixtures/rails-app-containerfile is a complete recipe, node 20 and
    # yarn included):
    # FROM docker.io/library/ruby:3.3-alpine
    # RUN apk add --no-cache build-base libpq-dev yaml-dev libxml2-dev libxslt-dev \\
    #       zlib-dev gcompat tzdata chromium postgresql16 postgresql16-client redis
    # ENV BUNDLE_PATH=/workspace/vendor/bundle

    # --- customize: other agents — only pi is installed above -----------------
    # `shotgun --agent claude|codex` needs that agent's binary in the image (the
    # default image ships both, pinned like this):
    # RUN apk add --no-cache libgcc libstdc++ bubblewrap
    # RUN npm install -g --ignore-scripts @anthropic-ai/claude-code@2.1.337 @openai/codex@0.174.0 \\
    #  && node /usr/local/lib/node_modules/@anthropic-ai/claude-code/install.cjs \\
    #  && npm cache clean --force

    # dev user; uid #{Shotgun::Images::UID} — must sit OUTSIDE the nested engine's id
    # range (1..65534) and match the launcher's dev uid. The own-uid slot maps
    # here so repo files keep dev ownership.
    RUN addgroup -g #{Shotgun::Images::GID} #{Shotgun::Images::USER} \\
     && adduser -D -u #{Shotgun::Images::UID} -G #{Shotgun::Images::USER} -s /bin/bash -h /home/#{Shotgun::Images::USER} #{Shotgun::Images::USER} \\
     && mkdir -p /home/dev/.local/share/containers /home/dev/.pi \\
     && mkdir -p /home/dev/.pi/agent/skills /home/dev/.pi/agent/themes /home/dev/.pi/agent/prompts \\
                  /home/dev/.pi/agent/extensions /home/dev/.pi/agent/sessions /home/dev/.pi/agent/npm \\
     && chown -R #{Shotgun::Images::USER}:#{Shotgun::Images::USER} /home/dev

    # The named state volume is seeded from the image on first use. pi writes
    # sessions/ and npm/ inside .pi/agent, and the launcher bind-mounts ro config
    # over the resource dirs; podman creates any missing bind target's PARENTS as
    # root, which would leave a root-owned .pi/agent that pi (dev) cannot write
    # into. Pre-creating the skeleton makes the seeded volume dev-owned.

    # subuids/subgids for the *nested* rootless engine, expressed in the sandbox's
    # own namespace ids: the launcher maps sandbox ids 0..65534 to host ids, so
    # nested newuidmap writes 1..65534 -> sandbox 1..65534 — contiguous, since
    # newuidmap rejects ranges containing the user's own uid (#{Shotgun::Images::UID})
    # and a hole would compress nested container ids below 65534.
    RUN echo "dev:1:65534" > /etc/subuid \\
     && echo "dev:1:65534" > /etc/subgid \\
     && chmod u+s /usr/bin/newuidmap /usr/bin/newgidmap \\
     && mkdir -p /run/user/dev/containers/run/networks /run/user/dev/podman \\
     && chown -R #{Shotgun::Images::USER}:#{Shotgun::Images::USER} /run/user/dev \\
     && chmod 700 /run/user/dev
    # podman's rootless netns remounts /run and only carries XDG_RUNTIME_DIR across;
    # unset, netavark can't see the runroot (ipam.db / aardvark-dns dir ENOENT)
    ENV XDG_RUNTIME_DIR=/run/user/dev
    # nested engine: vfs (no overlay mount needed), storage under the agent home.
    # Networking: pasta (podman's rootless default) hangs inside a nested user
    # namespace, so the nested engine uses slirp4netns instead.

    # plumbing: the nested engine's storage/network config and the launcher's
    # entrypoint, embedded in the recipe because a scaffold is one self-contained
    # file (the default image ships the same bytes as files next to its recipe).
    # Not a customization point: decode, write, make executable, own.
    RUN mkdir -p /home/dev/.config/containers \\
     && #{embedded(STORAGE_CONF, "/home/dev/.config/containers/storage.conf")} \\
     && #{embedded(CONTAINERS_CONF, "/home/dev/.config/containers/containers.conf")} \\
     && #{embedded(ENTRYPOINT_SH, Shotgun::Images::ENTRYPOINT)} \\
     && #{embedded(HEALTHCHECKS_SH, HEALTHCHECKS_PATH)} \\
     && chmod 0755 #{Shotgun::Images::ENTRYPOINT} #{HEALTHCHECKS_PATH} \\
     && chown -R #{Shotgun::Images::USER}:#{Shotgun::Images::USER} /home/dev/.config

    USER #{Shotgun::Images::USER}
    WORKDIR #{Shotgun::Images::WORKDIR}
    ENTRYPOINT ["#{Shotgun::Images::ENTRYPOINT}"]
    CMD ["pi"]
  CONT
  .freeze

  # Scaffolds one repo: writes the starting Containerfile (creating its parent
  # directories) and sets `containerfile = "<rel_path>"` in .pi-sandbox. No
  # prompt, approval or build; the next `shotgun` launch treats the file like
  # any other Containerfile.
  #
  # Fail closed, all-or-nothing: every check, and a re-parse of the generated
  # config (verify_config), runs before anything is written, so a conflicting
  # or unrecognizable config leaves the repo untouched; a write that fails
  # partway removes what this call created.
  #
  # The checks can't be trusted at write time: an agent in a running sandbox
  # can swap .pi-sandbox or a parent directory for a symlink, or plant a file
  # at the target, between check and write. write_all therefore never follows
  # a path it checked earlier.
  # @param repo_dir [String] the repo to scaffold in
  # @param rel_path [String] target Containerfile path, repo-relative
  # @param hook [#call, nil] test seam, never set by the CLI: called with
  #   :create_target just before the exclusive create of the Containerfile and
  #   with :replace_config just before the new config replaces .pi-sandbox, so
  #   tests can land a swap exactly in the race window
  # @return [String] the rel_path as written into the config
  # @raise [Shotgun::Error] when the repo directory is missing, the target
  #   path escapes the repo (including through a symlinked parent), the target
  #   is the .pi-sandbox config itself (any spelling, or a symlink to it), the target
  #   already exists (never overwritten — a dangling symlink counts, as does a
  #   file planted after the check), .pi-sandbox is malformed, a symlink, a
  #   directory, or already sets image or containerfile (mutual exclusion), the
  #   edit scaffold would make doesn't read back as a valid, conflict-free
  #   config, or a write fails (the repo is then left as it was)
  def self.run(repo_dir, rel_path: DEFAULT_REL_PATH, hook: nil)
    root = Shotgun::Paths.repo_root(repo_dir)
    rel = check_rel(rel_path)
    target = check_target(root, rel)
    check_config_file(root)

    existing, config_mode = read_config(root)
    new_config =
      if existing
        upsert_config_line(existing, rel)
      else
        "#{toml_key("containerfile", rel)}\n"
      end
    # before the Containerfile lands, so a config scaffold can't edit safely
    # costs the repo nothing at all
    verify_config(existing, new_config, rel)

    write_all(root, target, rel, new_config, config_mode || 0o644, hook: hook)
    rel
  end

  # @param root [String] repo realpath  @param rel [String]
  # @return [String] the absolute path to write
  # @raise [Shotgun::Error] when the target is outside the repo, is the config
  #   itself, or already exists
  def self.check_target(root, rel)
    abs = File.expand_path(rel, root)
    unless Shotgun::Paths.inside?(abs, root)
      raise Shotgun::Error, "#{rel}: scaffold target must live inside the repo"
    end
    # the config write would clobber a recipe written to the config's own path;
    # `abs` is lexically normalized, so ./.pi-sandbox and x/../.pi-sandbox land
    # here too. An in-repo symlink to the config is the same file by inode.
    config_abs = File.join(root, Shotgun::Override::FILENAME)
    if abs == config_abs || same_file?(abs, config_abs)
      raise Shotgun::Error,
            "#{rel}: scaffold target is the sandbox config (#{Shotgun::Override::FILENAME}) — " \
            "pick a different Containerfile path"
    end
    # refuse before resolving anything: an existing target (a dangling
    # symlink included) is never overwritten and never realpath'ed
    raise Shotgun::Error, "#{rel}: already exists — scaffold never overwrites an existing file" if
      File.symlink?(abs) || File.exist?(abs)

    resolve_target(root, rel, abs)
  end
  private_class_method :check_target

  # @param root [String] repo realpath
  # @return [void]
  # @raise [Shotgun::Error] when .pi-sandbox already sets image or containerfile
  def self.check_config_file(root)
    override = Shotgun::Override.load(root)
    if override.image
      raise Shotgun::Error, "#{Shotgun::Override::FILENAME}: image is already set — image and containerfile are mutually exclusive"
    end
    return unless override.containerfile

    raise Shotgun::Error, "#{Shotgun::Override::FILENAME}: containerfile is already set (#{override.containerfile}) — remove it first"
  end
  private_class_method :check_config_file

  # @param a [String]  @param b [String]
  # @return [Boolean] whether both paths exist and are the same file (inode)
  def self.same_file?(a, b)
    File.exist?(a) && File.exist?(b) && File.identical?(a, b)
  end
  private_class_method :same_file?

  # Reads the config the edit is based on without following a symlink, and
  # judges it by the opened file itself (fstat), not by a second lookup of the
  # path. This is the only symlink authority: the lookup below runs only after
  # the open has already refused, to pick the most specific message.
  # @param root [String] repo realpath
  # @return [Array(String, Integer), Array(nil, nil)] its bytes and permission
  #   bits, or nils when there is no config
  # @raise [Shotgun::Error] when .pi-sandbox is a symlink or not a file
  def self.read_config(root)
    config_path = File.join(root, Shotgun::Override::FILENAME)
    # NONBLOCK: a FIFO swapped in would otherwise hang the open
    File.open(config_path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
      stat = f.stat
      raise Shotgun::Error, "#{Shotgun::Override::FILENAME}: not a file" unless stat.file?

      [f.read, stat.mode & 0o777]
    end
  rescue Errno::ENOENT
    [nil, nil]
  rescue Errno::ELOOP
    raise Shotgun::Error, "#{Shotgun::Override::FILENAME}: #{symlink_problem(root, config_path)}"
  end
  private_class_method :read_config

  # @return [String] why a symlinked config is refused: one that dangles or
  #   points out of the repo would have been an outside write
  def self.symlink_problem(root, config_path)
    return "must live inside the repo" unless Shotgun::Paths.inside?(File.realpath(config_path), root)

    # even an in-repo link is refused: the config is replaced by rename, which
    # would swap the link for a plain file rather than edit its target
    "is a symlink — scaffold only edits a regular file; set containerfile by hand"
  rescue Errno::ENOENT
    "dangling symlink"
  end
  private_class_method :symlink_problem

  # @param rel_path [String]
  # @return [String] the trimmed repo-relative path
  # @raise [Shotgun::Error] when empty or absolute
  def self.check_rel(rel_path)
    rel = rel_path.to_s.strip
    raise Shotgun::Error, "scaffold: a Containerfile path is required" if rel.empty?
    raise Shotgun::Error, "#{rel}: scaffold target must be a repo-relative path" if rel.start_with?("/")

    rel
  end
  private_class_method :check_rel

  # Containment including symlinked parents: the deepest existing ancestor of
  # the target is realpath'ed (following any symlinks) and must still sit
  # inside the repo — otherwise writing the target would write outside it.
  # Called only when the target itself does not exist, so the walk can never
  # land on the target.
  # @param root [String] repo realpath  @param rel [String]
  # @param abs [String] the target path expanded inside root
  # @return [String] the absolute path to write
  # @raise [Shotgun::Error] when the target would land outside the repo
  def self.resolve_target(root, rel, abs)
    dir = abs
    dir = File.dirname(dir) while !File.exist?(dir) && dir != root
    real = File.realpath(dir)
    unless real == root || Shotgun::Paths.inside?(real, root)
      raise Shotgun::Error, "#{rel}: scaffold target must live inside the repo"
    end

    real + abs[dir.length..]
  end
  private_class_method :resolve_target

  # Rewrites only the empty-string image/containerfile lines of an existing
  # config (Override.load reads those as unset, but leaving them in place
  # would make the appended key a TOML duplicate) and appends the containerfile
  # line. Everything else — profile/paths/git, comments, order, and each key's
  # own spelling and spacing — is kept. A value that spans lines is not a line
  # this scanner can rewrite, so it stays untouched and verify_config refuses
  # the edit outright rather than writing a duplicate key.
  # @param text [String] current .pi-sandbox content  @param rel [String]
  # @return [String] the new content, always carrying the containerfile key
  def self.upsert_config_line(text, rel)
    placed = false
    body = text.lines.map do |line|
      match = EMPTY_KEY_LINE.match(line.chomp)
      next line unless match

      if bare_key(match[:key]) == "containerfile"
        placed = true
        "#{match[:indent]}#{match[:key]}#{match[:eq]}#{toml_quote(rel)}#{match[:tail]}\n"
      else
        # drop `image = ""` but keep its comment, if it had one
        comment = match[:tail].to_s[/#[^\n]*/]
        comment ? "#{match[:indent]}#{comment}\n" : ""
      end
    end.join
    body = "#{body}\n" unless body.empty? || body.end_with?("\n")
    placed ? body : "#{body}#{toml_key("containerfile", rel)}\n"
  end
  private_class_method :upsert_config_line

  # @param key [String] a matched key token, quoted or bare
  # @return [String] the key name it spells
  def self.bare_key(key)
    key.delete('"\'')
  end
  private_class_method :bare_key

  # Checks the config `run` is about to write against the one already in the
  # repo, key for key, before either lands on disk. TOML forbids duplicate keys
  # and the line scanner only knows the spellings in EMPTY_KEY_LINE, so an
  # empty containerfile value it can't match (a multi-line string, say) would
  # otherwise become a duplicate key that corrupts the config
  # mid-scaffold. Re-parsing catches that by semantics rather than text:
  # containerfile must read back as the path scaffold set, image must not be
  # set, and every other key must hold the value it had before — which also
  # catches a rewrite that reached inside a multi-line string value and edited
  # the line living in it. Anything else is a safe refusal with the repo
  # untouched: no directory, no Containerfile, no config write.
  # @param old_text [String, nil] the config being edited, nil when creating it
  # @param new_text [String] the generated config
  # @param rel [String] the containerfile path scaffold is setting
  # @return [void]
  # @raise [Shotgun::Error] naming .pi-sandbox when the generated config isn't a
  #   valid key-for-key edit: unparseable (a duplicate key among those), a
  #   containerfile that doesn't read back as rel, an image key left set, or any
  #   other key changed
  def self.verify_config(old_text, new_text, rel)
    others = ->(keys) { keys.reject { |key, _| key == :image || key == :containerfile } }
    before = old_text ? parse_config(old_text) : {}
    after = parse_config(new_text)

    unless after[:containerfile] == rel
      raise Shotgun::Error,
            "#{Shotgun::Override::FILENAME}: scaffold can't rewrite it safely — containerfile would " \
            "read back as #{after[:containerfile].inspect} (it is set in a form scaffold doesn't edit); " \
            "set the key by hand"
    end
    # an empty image line is one this scanner didn't recognize; Override.load
    # reads it as unset and mutual exclusion stays intact, so leave it alone
    if after[:image].is_a?(String) && !after[:image].empty?
      raise Shotgun::Error,
            "#{Shotgun::Override::FILENAME}: scaffold can't rewrite it safely — image would still be set " \
            "(#{after[:image].inspect}); remove that line first"
    end
    return if others.(before) == others.(after)

    changed = (others.(before).keys | others.(after).keys).uniq
              .reject { |key| others.(before)[key] == others.(after)[key] }
    raise Shotgun::Error,
          "#{Shotgun::Override::FILENAME}: scaffold can't rewrite it safely — the edit would change " \
          "#{changed.join(", ")}; edit the file by hand"
  end
  private_class_method :verify_config

  # @param text [String] config content
  # @return [Hash{Symbol => Object}] the parsed top-level keys
  # @raise [Shotgun::Error] when the text isn't valid TOML — TomlRB reports a
  #   duplicate key here (ValueOverwriteError), the escape the line scanner
  #   can't see on its own
  def self.parse_config(text)
    TomlRB.parse(text, symbolize_keys: true)
  rescue TomlRB::Error => e
    raise Shotgun::Error,
          "#{Shotgun::Override::FILENAME}: scaffold can't rewrite it safely — the result would not be " \
          "valid TOML (#{e.message.lines.first.to_s.strip}); edit the file by hand"
  end
  private_class_method :parse_config

  # @param key [String]  @param value [String]
  # @return [String] a `key = "value"` TOML line without the newline
  def self.toml_key(key, value)
    "#{key} = #{toml_quote(value)}"
  end
  private_class_method :toml_key

  # Basic-string quoting: backslash, double quote and control characters
  # escaped, so any repo-relative path round-trips through Override.load.
  # @param value [String]
  # @return [String] the quoted TOML string
  def self.toml_quote(value)
    escaped = value.gsub(/[\x00-\x1f"\\]/) do |c|
      {'"' => '\\"', "\\" => "\\\\"}.fetch(c) { format("\\u%04X", c.ord) }
    end
    "\"#{escaped}\""
  end
  private_class_method :toml_quote

  # The write phase, last: everything above has validated, so the only
  # failures left are environmental or a repo rewritten under us. On any of
  # them the target file, the temp config and the directories this call
  # created are removed again (best effort, empty directories only) and the
  # existing config is untouched, so a failed scaffold never leaves a
  # half-scaffold that the next run would refuse to overwrite.
  #
  # Race safety: nothing here re-walks a path that was checked earlier. The
  # repo root (a realpath) and then each parent of the target are opened one
  # component at a time without following symlinks, and every later operation
  # names its file relative to the already-open directory — so swapping a
  # parent for a symlink after it is opened can't redirect the write, and a
  # symlink there before it is opened fails the open (ELOOP). The Containerfile
  # is created O_EXCL|O_NOFOLLOW, so a file or symlink planted at the target
  # after the existence check fails the create instead of being truncated or
  # followed. The config is written to a fresh exclusive temp file in the root
  # and rename(2)d over .pi-sandbox: rename replaces the destination entry and
  # never follows a symlink there, so a swapped-in link is replaced, not
  # written through.
  # @param root [String] repo realpath  @param target [String] resolved target
  # @param rel [String]  @param new_config [String]
  # @param mode [Integer] permission bits for the new config (the old one's)
  # @param hook [#call, nil] see run
  # @return [void]
  # @raise [Shotgun::Error] naming the failure when a write fails
  def self.write_all(root, target, rel, new_config, mode, hook: nil)
    *parents, base = target.delete_prefix(root + File::SEPARATOR).split(File::SEPARATOR)
    dirs = [open_dir(root, rel)]
    undo = [] # lambdas that reverse each step done so far
    begin
      make_parents(dirs, parents, undo, rel)
      hook&.call(:create_target)
      create_containerfile(dirs.last, base, undo, rel)
      replace_config(dirs.first, new_config, mode, undo, hook)
    rescue StandardError => e
      # best effort: the original failure is what gets reported
      undo.reverse_each { |step| step.call rescue nil }
      raise if e.is_a?(Shotgun::Error)

      raise Shotgun::Error, "#{rel}: scaffold failed: #{e.message}"
    ensure
      dirs.each(&:close)
    end
  end
  private_class_method :write_all

  # Creates (or enters) each parent directory, appending every open directory
  # to `dirs` and a removal of each one it created to `undo`.
  def self.make_parents(dirs, parents, undo, rel)
    parents.each do |name|
      parent = dirs.last
      begin
        Dir.mkdir(at(parent, name), 0o755)
        undo << -> { Dir.rmdir(at(parent, name)) }
      rescue Errno::EEXIST
        nil # an existing parent is fine; open_dir below vets what it is
      end
      dirs << open_dir(at(parent, name), rel)
    end
  end
  private_class_method :make_parents

  # Exclusive create of the Containerfile in its open parent directory.
  def self.create_containerfile(dir, base, undo, rel)
    File.open(at(dir, base), File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o644) do |f|
      undo << -> { File.unlink(at(dir, base)) }
      f.chmod(0o644) # past the umask: the file is dev-writable
      f.write(TEMPLATE)
    end
  rescue Errno::EEXIST, Errno::ELOOP
    raise Shotgun::Error, "#{rel}: already exists — scaffold never overwrites an existing file"
  end
  private_class_method :create_containerfile

  # Writes the new config to an exclusive temp file in the repo root and
  # renames it over .pi-sandbox.
  def self.replace_config(root_dir, new_config, mode, undo, hook)
    temp = ".#{Shotgun::Override::FILENAME}.scaffold-#{SecureRandom.hex(8)}"
    undo << -> { File.unlink(at(root_dir, temp)) }
    File.open(at(root_dir, temp), File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |f|
      f.chmod(mode)
      f.write(new_config)
    end
    hook&.call(:replace_config)
    File.rename(at(root_dir, temp), at(root_dir, Shotgun::Override::FILENAME))
    undo.pop # the temp name is gone; nothing left to remove
  end
  private_class_method :replace_config

  # Opens a directory without following a symlink at its last component, and
  # checks the opened file itself is a directory.
  # @param path [String]  @param rel [String] the target, for the message
  # @return [File] the open directory, pinned against later path swaps
  # @raise [Shotgun::Error] when the path is now a symlink or not a directory
  def self.open_dir(path, rel)
    dir = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK)
    return dir if dir.stat.directory?

    dir.close
    raise Errno::ENOTDIR
  rescue Errno::ELOOP, Errno::ENOTDIR
    raise Shotgun::Error, "#{rel}: a parent directory changed while scaffolding (now a symlink or not a directory)"
  end
  private_class_method :open_dir

  # The path of `name` inside an open directory. Ruby has no openat(2), so
  # this goes through Linux's /proc/self/fd magic link, which resolves to the
  # directory the descriptor holds — wherever it has been moved, and whatever
  # now sits at its old path. Shotgun runs rootless Podman, so it is Linux-only.
  # @param dir [File] an open directory  @param name [String] one component
  # @return [String]
  def self.at(dir, name)
    "/proc/self/fd/#{dir.fileno}/#{name}"
  end
  private_class_method :at
end
