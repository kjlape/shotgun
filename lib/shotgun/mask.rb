require "digest"
require "find"
require_relative "error"
require_relative "paths"

# Secret files in the mounted repo tree, covered by empty read-only overlays
# (enhancements/archive/workspace-secret-masking.md), or, for the few an agent
# also writes to (WRITABLE_DEFAULTS), by a writable file of the session's own. The repo is the sandbox's one
# writable host path (read-only /host in git mode), so whatever secrets sit
# in its working tree — .env files, Rails master keys — would otherwise be
# one `cat` away from the agent.
class Shotgun::Mask
  # Built-in patterns. A pattern without a "/" matches a name at any depth
  # (like a gitignore line); one with a "/" is anchored at the repo root, and
  # "**/" spans zero or more directories. Defaults match files only (a symlink
  # to a file counts), so a Python virtualenv named .env/ keeps working.
  #
  # WRITABLE_DEFAULTS: Claude Code applies the env of a repo's uncommitted
  # local settings to itself, its tools and MCP servers, so a token kept there
  # would become the agent's. It also saves the user's choices there (MCP
  # server approvals), and a read-only file would make it ask again at every
  # start: the overlay is the session's own writable file, starting as `{}`.
  WRITABLE_DEFAULTS = %w[**/.claude/settings.local.json].freeze
  WRITABLE_CONTENT = "{}\n"
  DEFAULTS = %w[
    .env .env.*
    **/config/master.key **/config/credentials/*.key
    id_rsa id_dsa id_ecdsa id_ed25519
    *.p12 *.pfx
    .netrc .git-credentials .pgpass
  ].concat(WRITABLE_DEFAULTS).freeze

  # Templates that sit next to real .env files and hold no secrets by
  # convention. Exempt from DEFAULTS only: an explicit `mask` still covers them.
  DEFAULT_EXCEPTIONS = %w[.env.example .env.sample .env.template].freeze

  FNM = File::FNM_PATHNAME | File::FNM_DOTMATCH | File::FNM_EXTGLOB

  # rel: path relative to the repo root (symlinks resolved)  dir: a directory
  # writable: covered by a writable session file, not the shared empty one
  # source: that file's host path (place_overlays)
  Entry = Struct.new(:rel, :dir, :writable, :source, keyword_init: true)

  # masked:  [Entry] what gets an overlay, sorted by rel
  # exposed: [String] rels a default would mask but an `unmask` pattern exposes
  # outside: [String] matched symlinks whose target is outside the repo (or
  #          dangling): nothing to cover, since the target isn't mounted
  Result = Struct.new(:masked, :exposed, :outside, keyword_init: true)

  # Checks .pi-sandbox `mask`/`unmask` entries. They are repo-relative
  # patterns: an absolute, "~" or ".." entry could only be a mistake (the
  # walk never leaves the repo), so it is refused rather than ignored.
  # @param patterns [Object] the parsed TOML value  @param key [String] for messages
  # @return [Array<String>] patterns
  # @raise [Shotgun::Error] unless an array of valid pattern strings
  def self.validate!(patterns, key)
    unless patterns.is_a?(Array) && patterns.all?(String)
      raise Shotgun::Error, ".pi-sandbox: #{key} must be an array of strings"
    end

    patterns.each do |pattern|
      raise Shotgun::Error, ".pi-sandbox: #{key}: empty pattern" if pattern.strip.empty?
      if pattern.start_with?("/", "~")
        raise Shotgun::Error, ".pi-sandbox: #{key}: #{pattern.inspect} must be repo-relative"
      end
      if pattern.split("/").include?("..") || pattern.include?("\0")
        raise Shotgun::Error, ".pi-sandbox: #{key}: #{pattern.inspect} may not contain \"..\""
      end
    end
  end

  # Walks the repo once and decides what to cover. Final set:
  #   (DEFAULTS matches − DEFAULT_EXCEPTIONS − unmask matches) ∪ mask matches
  # The walk prunes .git (git's own data, guarded by GitDir), does not follow
  # symlinked directories (Find never does), and does not descend into a
  # directory it masks. It prunes nothing else: skipping node_modules/ or
  # vendor/ would make them hiding places. Cost is one directory listing per
  # directory, like GitTopology's scan.
  # A matched symlink is resolved on the host: a target inside the repo is
  # covered at the target's path (a bind follows the link anyway, and the
  # target may be reachable under its own name); a target outside the repo,
  # or none, is reported in `outside` and left alone — nothing outside the
  # repo is mounted there, so the link dangles in the sandbox.
  # A symlinked .claude/ is looked through for Claude's local settings: the
  # walk doesn't follow it, and the file's real name needn't match a default.
  # A file covered for two reasons (an explicit mask, a secret linked as
  # Claude's settings) gets the read-only overlay.
  # Only what exists now is covered: files created after launch are not, and
  # an entry that vanishes mid-walk (a build deleting files) is skipped.
  # @param repo_dir [String]  @param mask [Array<String>] extra patterns
  # @param unmask [Array<String>] patterns exempted from DEFAULTS
  # @return [Result]
  def self.resolve(repo_dir, mask: [], unmask: [])
    repo = File.realpath(repo_dir)
    masked = {}
    exposed = []
    outside = []
    Find.find(repo) do |path|
      next if path == repo

      rel = Shotgun::Paths.relative_to(path, repo)
      Find.prune if File.basename(path) == ".git"
      stat = begin
        File.lstat(path)
      rescue Errno::ENOENT, Errno::ENOTDIR, Errno::EACCES, Errno::ELOOP
        # gone (or unreachable) since Find listed it: nothing there to cover
        next
      end
      target = stat.symlink? ? link_target(path, repo) : rel
      dir = target ? File.directory?(File.join(repo, target)) : false
      explicit = mask.any? { |p| match?(p, rel, dir: dir || stat.directory?) }
      if !explicit && stat.symlink? && dir && File.basename(path) == ".claude" &&
         File.file?(File.join(repo, target, "settings.local.json"))
        # decided like any other file, under the name Claude opens it by
        rel = File.join(rel, "settings.local.json")
        target = link_target(File.join(repo, rel), repo)
        dir = false
        explicit = mask.any? { |p| match?(p, rel, dir: false) }
      end
      file = !stat.directory? && !(stat.symlink? && dir)

      default = file && default_match?(rel)
      next unless explicit || default

      if !explicit && unmask.any? { |p| match?(p, rel, dir: false) }
        exposed << rel
      elsif target.nil?
        outside << rel
      else
        writable = !explicit && writable_match?(rel)
        masked[target] = Entry.new(rel: target, dir: dir, writable: writable) if masked[target].nil? || !writable
        Find.prune if stat.directory?
      end
    end
    # a link into a masked directory is already covered, and a mount point
    # can't be made inside the read-only tmpfs anyway
    dirs = masked.values.select(&:dir).map(&:rel)
    entries = masked.values.reject { |e| dirs.any? { |d| Shotgun::Paths.inside?(e.rel, d) } }
    Result.new(masked: entries.sort_by(&:rel), exposed: exposed.sort, outside: outside.sort)
  end

  # @param pattern [String]  @param rel [String] repo-relative path
  # @param dir [Boolean] whether rel is a directory; a trailing "/" in the
  #   pattern matches directories only
  # @return [Boolean]
  def self.match?(pattern, rel, dir:)
    dir_only = pattern.end_with?("/")
    return false if dir_only && !dir

    pattern = pattern.sub(%r{/+\z}, "")
    if pattern.include?("/")
      File.fnmatch?(pattern, rel, FNM)
    else
      File.fnmatch?(pattern, File.basename(rel), FNM)
    end
  end

  # @param rel [String]  @return [Boolean] whether a built-in pattern covers rel
  def self.default_match?(rel)
    return false if DEFAULT_EXCEPTIONS.any? { |p| match?(p, rel, dir: false) }

    DEFAULTS.any? { |p| match?(p, rel, dir: false) }
  end

  # @param rel [String]  @return [Boolean] whether rel's default overlay is
  #   writable: only a WRITABLE_DEFAULTS pattern covers it
  def self.writable_match?(rel)
    WRITABLE_DEFAULTS.any? { |p| match?(p, rel, dir: false) } &&
      (DEFAULTS - WRITABLE_DEFAULTS).none? { |p| match?(p, rel, dir: false) }
  end

  # Gives each writable entry a session file of its own.
  # @param entries [Array<Entry>] their source is set
  # @param dir [String] the session's files dir (Paths.session_files_path)
  # @return [Hash{String => String}] name → content, what Paths.session_files
  #   creates before launch
  def self.place_overlays(entries, dir)
    entries.select(&:writable).to_h do |entry|
      name = "mask-#{Digest::SHA256.hexdigest(entry.rel)[0, 16]}.json"
      entry.source = File.join(dir, name)
      [name, WRITABLE_CONTENT]
    end
  end

  # @return [String, nil] the link's target relative to the repo, or nil when
  #   it dangles, leaves the repo, or lands in a .git dir
  def self.link_target(path, repo)
    real = File.realpath(path)
    rel = Shotgun::Paths.relative_to(real, repo)
    return nil if rel.nil? || rel.empty? || rel.split("/").include?(".git")

    rel
  rescue Errno::ENOENT, Errno::ELOOP, Errno::EACCES, Errno::ENOTDIR
    nil
  end
  private_class_method :link_target

  # Overlay flags for podman run, one per masked entry, under root
  # (/workspace, or /host in git mode).
  #   file → -v <source>:<root>/<rel>:ro,z
  #     A read-only bind of one shared empty host file (Paths.mask_source).
  #     Reads see 0 bytes; writes and chmod fail with EROFS; rm and mv fail
  #     with EBUSY (a mount point can't be unlinked or renamed in the
  #     namespace that holds it). Not /dev/null, nor podman's
  #     `--security-opt mask=` (which binds /dev/null too): a character
  #     device takes writes and discards them, so `echo x > .env` would
  #     "succeed" — and on a nodev bind it can't even be opened. :z gives the
  #     empty file the shared container label on SELinux hosts, as for the
  #     repo; shotgun owns the file, so relabeling it costs nothing.
  #   writable file → -v <entry.source>:<root>/<rel>:z
  #     The session's own file: the agent's writes land there, never in the
  #     repo's file, and go with the session. In git mode too, where /host is
  #     read-only and nothing has a reason to write it.
  #   dir  → --mount type=tmpfs,destination=<root>/<rel>,ro=true,
  #          tmpfs-mode=0555,tmpfs-size=4k,notmpcopyup
  #     An empty read-only tmpfs. notmpcopyup matters: podman copies what is
  #     under a tmpfs mount point into it by default, which would show the
  #     host directory's files through the mask.
  # The agent can't remove either: it has no CAP_SYS_ADMIN in the sandbox's
  # user namespace, and in any namespace it creates (unshare, the nested
  # engine in compose) the overlays are locked mounts, so the kernel refuses
  # to unmount them, to clear their read-only flag, or to bind /workspace
  # non-recursively (which would leave them behind). A recursive bind, what
  # nested containers get for `-v /workspace:…`, carries them along.
  # @param entries [Array<Entry>]  @param root [String]
  # @param source [String, nil] the empty file; required when any entry is a
  #   read-only file
  # @return [Array<String>]
  # @raise [Shotgun::Error] for a path podman's mount syntax can't express
  def self.args(entries, root:, source:)
    entries.flat_map do |entry|
      target = File.join(root, entry.rel)
      if target.match?(/[:,\n]/)
        raise Shotgun::Error, "can't mask #{entry.rel.inspect}: podman's mount syntax can't express a path " \
                              "with ':' or ','; rename it, or move it out of the repo"
      end

      if entry.dir
        ["--mount", "type=tmpfs,destination=#{target},ro=true,tmpfs-mode=0555,tmpfs-size=4k,notmpcopyup"]
      elsif entry.writable
        raise Shotgun::Error, "internal: no session file to mask #{entry.rel} with" unless entry.source

        ["-v", "#{entry.source}:#{target}:z"]
      else
        raise Shotgun::Error, "internal: no empty file to mask #{entry.rel} with" unless source

        ["-v", "#{source}:#{target}:ro,z"]
      end
    end
  end

  # @param result [Result]  @return [Array<String>] pre-launch summary lines
  def self.summary_lines(result)
    [*result.masked.map do |e|
       how = e.writable ? "as #{WRITABLE_CONTENT.strip}, writable, this session only" : "empty, read-only"
       "masked (#{how}): #{e.rel}#{"/" if e.dir}"
     end,
     *result.exposed.map { |rel| "not masked (unmask): #{rel}" },
     *result.outside.map { |rel| "not masked: #{rel} (symlink out of the repo; its target is not mounted)" }]
  end
end
