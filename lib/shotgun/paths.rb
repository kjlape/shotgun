require "fileutils"
require_relative "error"

class Shotgun::Paths
  SANDBOX_HOME = "/home/dev" # the image's dev user (container/Containerfile)

  # Validates the repo directory before it is mounted read/write at /workspace.
  # Symlinks are resolved so a link to $HOME is caught too.
  # @param repo_dir [String]
  # @raise [Shotgun::Error] if the repo doesn't exist (as a directory), is /,
  #   $HOME, an ancestor of $HOME, or reaches a PROTECTED_DIRS entry
  def self.validate_repo(repo_dir)
    home = self.home
    real = File.realpath(repo_dir)
    raise Shotgun::Error, "refusing to mount #{repo_dir.inspect} as the repo: not a directory" unless File.directory?(real)

    reason = home_exposure(real, home)
    raise Shotgun::Error, "refusing to mount #{repo_dir.inspect} as the repo: it is #{reason}" if reason

    hit = protected_hit(real, home)
    raise Shotgun::Error, "refusing to mount #{repo_dir.inspect} as the repo: it reaches ~/#{hit}, a protected path" if hit
  rescue Errno::ENOENT, Errno::ENOTDIR
    raise Shotgun::Error, "refusing to mount #{repo_dir.inspect} as the repo: no such directory"
  end

  # @param path [String] absolute  @param root [String] absolute
  # @return [Boolean] whether path is strictly under root (root itself is not)
  def self.inside?(path, root)
    path.start_with?(root + File::SEPARATOR)
  end

  # @param dir [String] a directory, possibly relative or symlinked
  # @return [String] its absolute path with symlinks resolved
  # @raise [Shotgun::Error] when the directory doesn't exist or can't be read
  def self.repo_root(dir)
    File.realpath(File.expand_path(dir))
  rescue Errno::ENOENT, Errno::EACCES, Errno::ENOTDIR
    raise Shotgun::Error, "#{dir}: repo directory not found"
  end

  # @return [String, nil] why mounting abs would expose $HOME, or nil if it wouldn't
  def self.home_exposure(abs, home)
    if abs == home
      "the home directory"
    elsif abs == "/" || home.start_with?("#{abs}/")
      "an ancestor of the home directory"
    end
  end

  # @return [String] $HOME, absolute and with symlinks resolved when it exists
  def self.home
    home = ENV["HOME"] or raise Shotgun::Error, "paths: HOME is not set"
    home = File.expand_path(home)
    File.exist?(home) ? File.realpath(home) : home
  end

  # Paths under $HOME that no whitelist may reach, nor any ancestor of one
  # (so "~/.config" is refused because of "~/.config/gh"): credential stores,
  # the host agents' own state (~/.pi, which also shadows the state volume;
  # Claude Code's ~/.claude and ~/.claude.json, which hold its credentials,
  # every project's transcripts and MCP server secrets; Codex's ~/.codex —
  # only Harness's vetted files from them ever reach a sandbox, read-only),
  # host podman storage (which also shadows the nested engine's), and
  # shotgun's own approvals (Approval::STORE), which the sandbox must not forge,
  # and herdr's config/state dirs, which hold its control sockets (a holder can
  # type into any host pane), the agent signing key's store
  # (.local/share/shotgun: the key is host-only, delivered by a transport,
  # never mounted), and the agent-state channels (STATE_ROOT) and session
  # files (SESSION_FILES_ROOT): a session sees only its own, through
  # state_dir and session_files, never another's.
  PROTECTED_DIRS = %w[
    .ssh .gnupg .aws .azure .kube .docker .password-store .netrc .git-credentials
    .config/gh .config/containers .local/share/keyrings
    .pi .claude .claude.json .codex .local/share/containers
    .config/shotgun
    .config/herdr .local/state/herdr
    .local/state/shotgun
    .local/share/shotgun
  ].freeze

  # Where each session's agent-state channel lives (StateBroker), one
  # directory per session id. Protected (.local/state/shotgun): only
  # state_dir hands one out. Under ~/.local/state, which no whitelist can
  # name anyway (it holds herdr's state), so protecting it narrows nothing.
  STATE_ROOT = File.join(".local", "state", "shotgun", "agent-state")
  # Where a session's own small files live (session_files): its writable mask
  # overlays (Mask) and filtered config copies (Harness), one directory per
  # session id, protected and handed out like STATE_ROOT's.
  SESSION_FILES_ROOT = File.join(".local", "state", "shotgun", "session-files")
  # what a state dir's name may be (Session ids, validated before this)
  STATE_ID = /\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/

  # @param id [String] the session id  @return [String] its state dir's
  #   path (nothing is created; the dry run and argv use this)
  # @raise [Shotgun::Error] on an id that could leave STATE_ROOT
  def self.state_dir_path(id)
    session_dir_path(id, STATE_ROOT, "agent state")
  end

  # @param id [String] the session id  @return [String] the dir its session
  #   files live in (nothing is created; the dry run and argv use this)
  # @raise [Shotgun::Error] on an id that could leave SESSION_FILES_ROOT
  def self.session_files_path(id)
    session_dir_path(id, SESSION_FILES_ROOT, "session files")
  end

  def self.session_dir_path(id, root, what)
    raise Shotgun::Error, "#{what}: bad session id #{id.inspect}" unless id.is_a?(String) && id.match?(STATE_ID)

    File.join(home, root, id)
  end
  private_class_method :session_dir_path

  # Creates and vets a session's agent-state dir, the one host path the
  # agent-state channel mounts into the sandbox (read-only). It is held to
  # mask_source's rules and more: exactly <home>/STATE_ROOT/<id> with no
  # symlink anywhere on the way (a planted link could aim the mount at
  # another dir), never $HOME or an ancestor, a fresh 0700 dir this user owns
  # (a leftover of a SIGKILLed launcher is removed first: ids are never
  # reused), and never a dir holding herdr's control socket
  # ($HERDR_SOCKET_PATH): that socket must never reach a sandbox.
  # @param id [String]  @return [String] the dir
  # @raise [Shotgun::Error] when it can't be made or fails a check
  def self.state_dir(id, env: ENV)
    make_session_dir(state_dir_path(id), "agent state", env)
  end

  # Creates a session's files, the host files bound one by one into its
  # sandbox: a writable mask overlay, a filtered config copy. Their dir is
  # held to state_dir's rules (only this session's, no symlink on the way,
  # fresh, 0700, owned); each file is new, 0600 (a copy may hold what the
  # user's own config does; the sandbox user is the host user in every uid
  # map, so it can read it) and sits directly in the dir.
  # @param id [String]  @param files [Hash{String => String}] name → content
  # @return [String] the dir
  # @raise [Shotgun::Error] when they can't be made or fail a check; nothing
  #   is left behind then
  def self.session_files(id, files, env: ENV)
    path = session_files_path(id)
    files.each_key do |name|
      raise Shotgun::Error, "session files: bad file name #{name.inspect}" unless name.match?(SESSION_FILE)
    end
    dir = make_session_dir(path, "session files", env)
    begin
      files.each do |name, content|
        File.open(File.join(dir, name), File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |f|
          f.write(content)
        end
      end
    rescue SystemCallError => e
      FileUtils.rm_rf(dir)
      raise Shotgun::Error, "session files: can't prepare #{dir}: #{e.message}"
    end
    dir
  end
  # a session file's name: no separators, no dot files
  SESSION_FILE = /\A[a-z0-9][a-z0-9.-]*\z/

  def self.make_session_dir(dir, what, env)
    root = File.dirname(dir)
    home = self.home
    raise Shotgun::Error, "#{what}: refusing #{root}: a symlink is on its path" unless resolve(root) == root

    FileUtils.mkdir_p(root, mode: 0o700)
    raise Shotgun::Error, "#{what}: refusing #{root}: a symlink is on its path" unless File.realpath(root) == root
    raise Shotgun::Error, "#{what}: #{dir} is a symlink; remove it" if File.symlink?(dir)

    FileUtils.rm_rf(dir)
    Dir.mkdir(dir, 0o700)
    stat = File.lstat(dir)
    unless stat.directory? && stat.owned? && File.realpath(dir) == dir
      raise Shotgun::Error, "#{what}: #{dir} must be a directory you own"
    end

    reason = home_exposure(dir, home)
    raise Shotgun::Error, "#{what}: refusing #{dir}: it is #{reason}" if reason
    refuse_herdr_socket(dir, what, env)
    dir
  rescue SystemCallError => e
    raise Shotgun::Error, "#{what}: can't prepare #{dir}: #{e.message}"
  end
  private_class_method :make_session_dir

  def self.refuse_herdr_socket(dir, what, env)
    socket = env["HERDR_SOCKET_PATH"].to_s
    return if socket.empty?

    real = resolve(File.expand_path(socket))
    return unless real == dir || inside?(real, dir) || inside?(dir, real)

    FileUtils.rm_rf(dir)
    raise Shotgun::Error, "#{what}: refusing #{dir}: herdr's control socket (#{socket}) would reach the sandbox"
  end
  private_class_method :refuse_herdr_socket

  # The one host file Mask binds read-only over every masked secret file,
  # under $HOME but outside every protected path.
  MASK_SOURCE = File.join(".cache", "shotgun", "empty")

  # Creates (when missing) and vets the empty file masked secrets are covered
  # with (Mask.args). It is mounted into every sandbox that masks a file, so
  # it is held to the rules of any other mount: no $HOME or ancestor, no
  # protected path, no symlink at its own name (a planted link could swap
  # another file in), and it must be a regular file this user owns with no
  # content, so the overlay really is empty. Kept 0444; a non-empty file
  # refuses the launch instead of being truncated, since something wrote it.
  # @return [String] the file's real path
  # @raise [Shotgun::Error] when the file can't be created or fails a check
  def self.mask_source
    home = self.home
    path = File.join(home, MASK_SOURCE)
    # checked before anything is created, and again on the result: a
    # symlinked ~/.cache must not lead shotgun to write into a protected dir
    refuse_mask_source(resolve(path), home)
    FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
    begin
      File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o444).close
    rescue Errno::EEXIST
      nil # vetted below
    end
    raise Shotgun::Error, "mask: #{path} is a symlink; remove it" if File.symlink?(path)

    real = File.realpath(path)
    refuse_mask_source(real, home)

    stat = File.lstat(real)
    unless stat.file? && stat.owned? && stat.size.zero?
      raise Shotgun::Error, "mask: #{real} must be an empty regular file you own; remove it and launch again"
    end

    File.chmod(0o444, real) unless (stat.mode & 0o777) == 0o444
    real
  rescue SystemCallError => e
    raise Shotgun::Error, "mask: can't prepare #{path}: #{e.message}"
  end

  def self.refuse_mask_source(abs, home)
    reason = home_exposure(abs, home)
    hit = protected_hit(abs, home)
    raise Shotgun::Error, "mask: refusing #{abs} as the overlay: it is #{reason}" if reason
    raise Shotgun::Error, "mask: refusing #{abs} as the overlay: it reaches ~/#{hit}" if hit
  end
  private_class_method :refuse_mask_source

  # Expands and validates extra host paths. .pi-sandbox is committed in the
  # repo, so its entries are untrusted: only two forms are allowed, and "~/..."
  # entries also need the user's approval before launch (Approval.check).
  #   "tmp/"      repo-relative; must stay inside the repo after symlinks resolve
  #   "~/.bundle" under a dot-directory of $HOME (not a sibling repo), never a
  #               protected path; symlinks (e.g. stow) may point anywhere
  #               that isn't $HOME, an ancestor of it, or protected
  # @param repo_dir [String]  @param raw [Array<String>]
  # @return [Array<String>] absolute whitelisted paths, symlinks resolved
  # @raise [Shotgun::Error] on "", absolute paths, "~user", $HOME or its
  #   ancestors, PROTECTED_DIRS, or paths escaping the allowed forms
  def self.expand_and_validate(repo_dir, raw)
    home = self.home
    repo = File.realpath(repo_dir)

    raw.map do |entry|
      raise Shotgun::Error, "paths: empty entry" if entry.strip.empty?

      if entry == "~" || entry.start_with?("~/")
        abs = File.expand_path(entry[1..].sub(%r{\A/*}, ""), home)
        refuse_home_exposure(abs, home, entry)
        first = relative_to(abs, home)&.split("/")&.first
        unless first&.start_with?(".")
          raise Shotgun::Error, "paths: #{entry.inspect} must be under a dot-directory of home (like \"~/.bundle\")"
        end
      elsif entry.start_with?("~")
        raise Shotgun::Error, "paths: #{entry.inspect}: ~user paths are not allowed; use \"~/...\""
      elsif entry.start_with?("/")
        raise Shotgun::Error, "paths: #{entry.inspect}: absolute paths are not allowed; use a repo-relative path or \"~/.<dir>\""
      else
        abs = File.expand_path(entry, repo)
        raise Shotgun::Error, "paths: #{entry.inspect} escapes the repo" unless relative_to(abs, repo)
      end

      real = resolve(abs)
      if relative_to(abs, repo) && !relative_to(real, repo)
        raise Shotgun::Error, "paths: #{entry.inspect} is a symlink out of the repo (to #{real})"
      end
      refuse_home_exposure(real, home, entry)
      [abs, real].each { |p| refuse_protected(p, home, entry) }
      real
    end
  end

  # Turns validated entries into bind mounts. "~/..." entries mount at the same
  # place under the sandbox user's home; repo-relative entries are already
  # visible under /workspace and need no mount. Missing host paths are skipped
  # (podman refuses to bind a nonexistent source).
  # @param raw [Array<String>] entries as written  @param hosts [Array<String>]
  #   the matching expand_and_validate result
  # @return [Array(Array<Array(String, String)>, Array<String>)] [mounts, skipped entries]
  def self.mounts(raw, hosts)
    home = self.home
    mounts = []
    skipped = []
    raw.zip(hosts).each do |entry, host|
      next unless entry.start_with?("~/")

      unless File.exist?(host)
        skipped << entry
        next
      end
      rel = relative_to(File.expand_path(entry[2..], home), home)
      mounts << [host, File.join(SANDBOX_HOME, rel)]
    end
    [mounts, skipped]
  end

  def self.refuse_home_exposure(abs, home, entry)
    reason = home_exposure(abs, home) or return
    raise Shotgun::Error, "paths: refusing to whitelist #{reason} (#{entry.inspect})"
  end

  def self.refuse_protected(abs, home, entry)
    hit = protected_hit(abs, home)
    raise Shotgun::Error, "paths: refusing to whitelist a protected path (#{entry.inspect} reaches ~/#{hit})" if hit
  end

  # @return [String, nil] the PROTECTED_DIRS entry abs is, is under, or contains
  def self.protected_hit(abs, home)
    rel = relative_to(abs, home) or return
    PROTECTED_DIRS.find { |c| rel == c || rel.start_with?("#{c}/") || c.start_with?("#{rel}/") }
  end

  # @return [String, nil] abs relative to dir ("" when equal), nil if outside it
  def self.relative_to(abs, dir)
    return "" if abs == dir
    return abs.delete_prefix("#{dir}/") if abs.start_with?("#{dir}/")
    return abs.delete_prefix("/") if dir == "/"

    nil
  end

  # Resolves symlinks in the longest existing prefix of abs; the rest may not exist yet.
  def self.resolve(abs)
    return File.realpath(abs) if File.exist?(abs)
    raise Shotgun::Error, "paths: #{abs} is a dangling symlink" if File.symlink?(abs)

    parent = File.dirname(abs)
    return abs if parent == abs

    File.join(resolve(parent), File.basename(abs))
  end
end
