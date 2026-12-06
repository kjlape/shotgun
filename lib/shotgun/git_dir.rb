require "fileutils"
require_relative "error"
require_relative "paths"

class Shotgun::GitDir
  WORKSPACE = "/workspace"
  # Sandbox paths shotgun mounts something of its own on: the workspace, git
  # mode's read-only /host, the state volume, the agent-state channel and
  # Codex's forwarded config (/opt/shotgun), the signing key copy
  # (/run/secrets) and the agents' session-only homes. A common dir may sit
  # next to them but not on, in or above them.
  RESERVED = [WORKSPACE, "/host", "#{Shotgun::Paths::SANDBOX_HOME}/.pi", "/opt/shotgun", "/run/secrets",
              "#{Shotgun::Paths::SANDBOX_HOME}/.claude", "#{Shotgun::Paths::SANDBOX_HOME}/.codex"].freeze

  # A linked worktree's (or submodule's) .git is a file pointing at a git dir
  # outside the repo, usually <main checkout>/.git/worktrees/<name>. Git inside
  # the sandbox needs that dir, and the common dir holding objects/refs, at
  # the path the .git file names, so mount the common dir there. It is the
  # same repository, never a sibling one.
  # @param repo_dir [String] absolute repo path
  # @param root [String] where the repo sits in the sandbox: /workspace, or
  #   /host in git mode; a relative gitdir: line is translated against it
  # @return [Array(String, String), nil] [host, container] bind, or nil when
  #   .git is a directory, absent, or points inside the repo
  # A relative gitdir: line (git worktree add --relative-paths) is translated
  # against root with .. clamped at /, so where it lands depends on the host
  # layout: a main checkout named "workspace" next to the worktree would land
  # on /workspace/.git and break the launch. Such a path is refused.
  # @raise [Shotgun::Error] on a malformed .git file, a git dir that would
  #   expose $HOME or a protected path, or one that would land on a path the
  #   sandbox reserves (RESERVED)
  def self.mount(repo_dir, root: WORKSPACE)
    dotgit = File.join(repo_dir, ".git")
    return nil unless File.file?(dotgit)

    host, container = common_dir(dotgit, root: root)
    return nil if Shotgun::Paths.relative_to(host, repo_dir)

    unless File.directory?(File.join(host, "objects"))
      raise Shotgun::Error, "#{dotgit}: #{host} is not a git directory"
    end

    home = Shotgun::Paths.home
    real = File.realpath(host)
    reason = Shotgun::Paths.home_exposure(real, home)
    hit = Shotgun::Paths.protected_hit(real, home)
    raise Shotgun::Error, "#{dotgit}: refusing to mount #{real}: it is #{reason}" if reason
    raise Shotgun::Error, "#{dotgit}: refusing to mount #{real}: it reaches ~/#{hit}" if hit
    if (clash = sandbox_clash(container))
      raise Shotgun::Error, "#{dotgit}: the git dir #{real} lands on #{container} in the sandbox, which " \
                            "overlaps #{clash}; move the worktree or recreate it with absolute paths"
    end

    [real, container]
  end

  # @param container [String] absolute sandbox path
  # @return [String, nil] the RESERVED path container is, sits in or contains
  def self.sandbox_clash(container)
    RESERVED.find do |reserved|
      Shotgun::Paths.relative_to(container, reserved) || Shotgun::Paths.relative_to(reserved, container)
    end
  end

  # Host git runs code the git dir names: hooks, and config keys such as
  # core.fsmonitor, core.hooksPath, or the filter/diff drivers info/attributes
  # would need. Those are bound read-only over the writable mounts, so nothing
  # the agent plants runs on the user's next host `git status`. .git itself is
  # bound too (read-only when it is a worktree's file): a mount point can't be
  # renamed or replaced, so the agent can't swap in a git dir of its own.
  # config.worktree counts only under extensions.worktreeConfig, which the
  # read-only config fixes. Each existing submodule git dir, nested ones
  # included, gets the same hooks/config guards. A core.hooksPath inside the
  # repo (the common .githooks/) is bound read-only too, so the agent can't
  # edit the hooks it names. Missing hooks dirs and config files are created
  # on the host first; podman can't bind a missing source. The binds carry no
  # SELinux label: the repo's or the common dir's :z already covers them.
  # @param repo_dir [String] absolute repo path, after mount has validated it
  # @return [Array<Array(String, String, String)>] [host, container, options]
  #   binds, parents before children
  # @raise [Shotgun::Error] when .git is a symlink (it can't be pinned)
  def self.guards(repo_dir)
    dotgit = File.join(repo_dir, ".git")
    raise Shotgun::Error, "#{dotgit}: a symlinked .git is not supported" if File.symlink?(dotgit)
    return [] unless File.exist?(dotgit)

    pin = [dotgit, "#{WORKSPACE}/.git"]
    if File.directory?(dotgit)
      host, container = pin
      guards = [[*pin, "rw"]]
    else
      host, container = common_dir(dotgit)
      guards = [[*pin, "ro"]]
      if (rel = Shotgun::Paths.relative_to(host, repo_dir))
        container = File.join(WORKSPACE, rel)
        guards << [host, container, "rw"]
      else
        host = File.realpath(host)
      end
    end

    guards.concat(guard_git_dir(host, container, repo_dir, repo_dir))
    submodule_dirs(host).each do |dir|
      guards.concat(guard_git_dir(dir, File.join(container, Shotgun::Paths.relative_to(dir, host)), repo_dir,
                                  submodule_work_tree(dir)))
    end
    guards.uniq
  end

  # The read-only hooks, config and (under extensions.worktreeConfig)
  # config.worktree binds for one git dir, creating any that are missing,
  # then the core.hooksPath directory when that sits inside the repo.
  def self.guard_git_dir(host, container, repo_dir, work_tree)
    FileUtils.mkdir_p(File.join(host, "hooks"))
    FileUtils.touch(File.join(host, "config"))
    guards = [
      [File.join(host, "hooks"), File.join(container, "hooks"), "ro"],
      [File.join(host, "config"), File.join(container, "config"), "ro"]
    ]
    if worktree_config?(File.join(host, "config"))
      [host, *worktree_dirs(host)].each do |dir|
        target = File.join(container, Shotgun::Paths.relative_to(dir, host), "config.worktree")
        FileUtils.touch(File.join(dir, "config.worktree"))
        guards << [File.join(dir, "config.worktree"), target, "ro"]
      end
    end
    hooks_path_sources(host, work_tree).each do |config, tree|
      guard = hooks_path_guard(host, repo_dir, tree, config: config)
      guards << guard if guard
    end
    guards.concat(include_guards(host, container, repo_dir))
    guards.uniq
  end

  # git follows include.path and includeIf.*.path in the config, so a target
  # the agent can write (in the repo, or the writable git dir) lets it set
  # core.fsmonitor, core.hooksPath or filter drivers host git then runs. The
  # scan starts from the config and, under extensions.worktreeConfig, every
  # config.worktree (the main dir's and each linked worktree's), which git
  # reads too; relative targets resolve against the including file. Each
  # target is bound read-only, nested includes too. includeIf conditions are
  # not evaluated: guarding a target that never applies is harmless. Paths
  # resolve like git's (~/ against $HOME, relative against the including
  # file's directory) with symlinks followed; missing targets are created as
  # empty files, since podman can't bind a missing source and the agent could
  # otherwise create them. Targets outside the repo and git dir need no guard,
  # and the config itself and files under hooks/ are already bound. A target
  # that is, or contains, the repo root or git dir, or reaches $HOME or a
  # protected path, is refused. The raw values come from `git config --file`
  # without --includes, which runs nothing from the repo.
  # @return [Array<Array(String, String, String)>] [host, container, "ro"] binds
  # @raise [Shotgun::Error] when an include target can't be bound safely
  def self.include_guards(host, container, repo_dir)
    config = File.join(host, "config")
    home = Shotgun::Paths.home
    repo = Shotgun::Paths.resolve(repo_dir)
    gitdir = Shotgun::Paths.resolve(host)
    covered = [Shotgun::Paths.resolve(config), File.join(gitdir, "hooks")]
    queue = hooks_path_sources(host, nil).map(&:first)
    seen = []
    guards = []
    until queue.empty?
      file = queue.shift
      include_values(file).each do |value|
        path = value.start_with?("~/") ? File.join(home, value[2..]) : value
        path = Shotgun::Paths.resolve(File.expand_path(path, File.dirname(file)))
        next if seen.include?(path)

        seen << path
        queue << path if File.file?(path)
        next if covered.any? { |c| Shotgun::Paths.relative_to(path, c) }

        bind = include_bind(path, gitdir, container, repo) or next
        reason = Shotgun::Paths.home_exposure(path, home)
        hit = Shotgun::Paths.protected_hit(path, home)
        reason ||= "the repo root or its git dir" if path == repo || Shotgun::Paths.relative_to(repo, path) ||
          Shotgun::Paths.relative_to(gitdir, path)
        reason ||= "~/#{hit}" if hit
        raise Shotgun::Error, "#{config}: include path #{value} resolves to #{path}, which is #{reason}: refusing to mount it" if reason
        raise Shotgun::Error, "#{config}: include path #{value} resolves to #{path}, a directory" if File.directory?(path)

        FileUtils.mkdir_p(File.dirname(path))
        FileUtils.touch(path)
        guards << [path, bind, "ro"]
      end
    end
    guards
  end

  # Where an include target sits in the sandbox: under the git dir's mount, or
  # under /workspace; nil when the sandbox can't write it. A target above the
  # repo (a directory containing it) maps to the repo root so it is refused.
  def self.include_bind(path, gitdir, container, repo)
    if (rel = Shotgun::Paths.relative_to(path, gitdir))
      File.join(container, rel)
    elsif (rel = Shotgun::Paths.relative_to(path, repo))
      File.join(WORKSPACE, rel)
    elsif Shotgun::Paths.relative_to(repo, path) || Shotgun::Paths.relative_to(gitdir, path)
      WORKSPACE
    end
  end

  # Raw include.path / includeIf.*.path values of one config file, no
  # includes followed; [] for a missing or unreadable file.
  def self.include_values(file)
    return [] unless File.file?(file)

    out = IO.popen(["git", "config", "--file", file, "--get-regexp", '^include(if\..*)?\.path$'],
                   err: File::NULL, &:read)
    out.lines.filter_map { |l| l.chomp.split(" ", 2)[1] }
  rescue Errno::ENOENT # no git on the host: nothing there to run the config
    []
  end

  # Host git runs hooks from core.hooksPath, which the read-only config pins
  # but whose files it doesn't: a .githooks/ in the work tree is as writable
  # as the rest of /workspace. Resolved the way git does (~/ against $HOME, a
  # relative value against the work tree hooks run in) with symlinks followed,
  # so a link can't dodge the bind. Outside the repo there is nothing to
  # guard, and the hooks/ bind already covers a path under it. A directory
  # that is, or contains, the repo root or this git dir can't be bound
  # read-only without breaking the checkout, and one reaching $HOME or a
  # protected path must not be mounted: both are refused. A missing directory
  # is created, since podman can't bind a missing source and the agent could
  # otherwise create it. Config is read with `git config --file`, which runs
  # nothing from the repo.
  # @param work_tree [String, nil] where hooks run; nil when there is none
  # @return [Array(String, String, String), nil] a [host, container, "ro"] bind
  # @raise [Shotgun::Error] when the hooks path can't be bound safely
  def self.hooks_path_guard(host, repo_dir, work_tree, config: File.join(host, "config"))
    value = config_value(config, "core.hooksPath")
    return nil if value.nil? || value.empty?

    home = Shotgun::Paths.home
    path = value.start_with?("~/") ? File.join(home, value[2..]) : value
    unless path.start_with?("/")
      return nil unless work_tree

      path = File.expand_path(path, work_tree)
    end
    path = Shotgun::Paths.resolve(path)
    repo = Shotgun::Paths.resolve(repo_dir)
    rel = Shotgun::Paths.relative_to(path, repo) or return nil
    return nil if Shotgun::Paths.relative_to(path, File.join(File.realpath(host), "hooks"))

    reason = Shotgun::Paths.home_exposure(path, home)
    hit = Shotgun::Paths.protected_hit(path, home)
    reason ||= "the repo root or its git dir" if rel.empty? || Shotgun::Paths.relative_to(File.realpath(host), path)
    reason ||= "~/#{hit}" if hit
    raise Shotgun::Error, "#{config}: core.hooksPath #{value} resolves to #{path}, which is #{reason}: refusing to mount it" if reason

    FileUtils.mkdir_p(path)
    [path, File.join(WORKSPACE, rel), "ro"]
  end

  # Every config file that may set core.hooksPath for a git dir, with the work
  # tree its relative value resolves against: the config, and under
  # extensions.worktreeConfig each config.worktree (git lets it override the
  # config). A linked worktree's own work tree is where its gitdir file points.
  def self.hooks_path_sources(host, work_tree)
    sources = [[File.join(host, "config"), work_tree]]
    return sources unless worktree_config?(File.join(host, "config"))

    sources << [File.join(host, "config.worktree"), work_tree]
    worktree_dirs(host).each do |dir|
      pointer = File.join(dir, "gitdir")
      tree = File.file?(pointer) ? File.dirname(File.read(pointer).strip) : nil
      sources << [File.join(dir, "config.worktree"), tree]
    end
    sources
  end

  # A submodule's work tree, from the core.worktree its git dir records
  # (relative to that git dir); nil when it has none.
  def self.submodule_work_tree(gitdir)
    value = config_value(File.join(gitdir, "config"), "core.worktree")
    value && !value.empty? ? File.expand_path(value, gitdir) : nil
  end

  def self.worktree_dirs(gitdir)
    Dir.glob(File.join(gitdir, "worktrees", "*/")).map { |d| d.chomp("/") }.sort
  end

  # Submodule git dirs sit under the common dir's modules/ (or, for a
  # submodule checked out in a linked worktree, that worktree's
  # worktrees/<name>/modules/), named by the submodule's name, which may hold
  # slashes; a submodule's own submodules nest under its modules/. All of
  # them sit inside the writable .git or common-dir mount, and host
  # `git status` recurses into submodules, so each needs the same guards.
  # Symlinks are not followed: the bind would land on their target.
  # @return [Array<String>] submodule git dirs, parents before children
  def self.submodule_dirs(gitdir)
    [gitdir, *worktree_dirs(gitdir)].flat_map { |dir| git_dirs_under(File.join(dir, "modules")) }
  end

  def self.git_dirs_under(dir)
    return [] if File.symlink?(dir) || !File.directory?(dir)

    Dir.children(dir).sort.flat_map do |child|
      path = File.join(dir, child)
      next [] if File.symlink?(path) || !File.directory?(path)
      next git_dirs_under(path) unless File.file?(File.join(path, "HEAD")) && File.directory?(File.join(path, "objects"))

      [path, *submodule_dirs(path)]
    end
  end

  # @param root [String] the repo's path in the sandbox
  # @return [Array(String, String)] [host, container] paths of the common git
  #   dir a .git file leads to
  def self.common_dir(dotgit, root: WORKSPACE)
    gitdir = File.read(dotgit)[/\Agitdir: (.+)$/, 1]&.strip or
      raise Shotgun::Error, "#{dotgit}: expected a \"gitdir: <path>\" line"
    repo_dir = File.dirname(dotgit)
    host_gitdir = File.expand_path(gitdir, repo_dir)
    container_gitdir = File.expand_path(gitdir, root)

    commondir = File.join(host_gitdir, "commondir")
    common = File.file?(commondir) ? File.read(commondir).strip : "."
    [File.expand_path(common, host_gitdir), File.expand_path(common, container_gitdir)]
  end

  # Host git must not pick up a GIT_DIR or GIT_WORK_TREE the launcher itself
  # inherited (e.g. when started from a git hook): it would read another repo.
  CLEAN_ENV = {"GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_COMMON_DIR" => nil}.freeze

  # The commit the host checkout has at launch; the clone starts here and
  # deliver counts the agent's commits from it. `git rev-parse` runs no hooks
  # or fsmonitor. The repo dir itself must hold .git: a subdirectory of some
  # other repo would resolve that repo's HEAD, and /host couldn't be cloned.
  # @param repo_dir [String]  @return [String] 40-hex SHA
  # @raise [Shotgun::Error] "git = true needs a git repo with at least one commit"
  def self.head(repo_dir)
    error = "git = true needs a git repo with at least one commit"
    raise Shotgun::Error, "#{error} (no .git in #{repo_dir})" unless File.exist?(File.join(repo_dir, ".git"))

    out = IO.popen(CLEAN_ENV, ["git", "-C", repo_dir, "rev-parse", "--verify", "--quiet", "HEAD^{commit}"],
                   err: File::NULL, &:read).strip
    raise Shotgun::Error, error unless $?.success? && out.match?(/\A\h{40}(\h{24})?\z/)

    out
  rescue Errno::ENOENT
    raise Shotgun::Error, "git = true needs git installed on the host"
  end

  # The identity the user's own commits in this repo would get:
  #   git -C <repo_dir> config --get user.name / user.email
  # This resolves system, global, includeIf and repo-local config, so a
  # per-repo email is honored. It reads values only and, like `rev-parse`,
  # runs no hooks or fsmonitor.
  # @param repo_dir [String]
  # @return [Hash] {name: String|nil, email: String|nil}, nil when unset or empty
  def self.identity(repo_dir)
    %w[name email].to_h do |key|
      value = IO.popen(CLEAN_ENV, ["git", "-C", repo_dir, "config", "--get", "user.#{key}"],
                       err: File::NULL, &:read).strip
      [key.to_sym, value.empty? ? nil : value]
    end
  rescue Errno::ENOENT
    {name: nil, email: nil}
  end

  # Reads the flag with `git config --file`, which runs nothing from the repo.
  def self.worktree_config?(config)
    out = IO.popen(["git", "config", "--file", config, "--bool", "--get", "extensions.worktreeConfig"],
                   err: File::NULL, &:read)
    out.strip == "true"
  rescue Errno::ENOENT # no git on the host: nothing there to run the config
    false
  end

  # One value from a config file, includes followed; nil when unset.
  def self.config_value(config, key)
    out = IO.popen(["git", "config", "--file", config, "--includes", "--get", key], err: File::NULL, &:read)
    $?.success? ? out.chomp : nil
  rescue Errno::ENOENT # no git on the host: nothing there to run the config
    nil
  end

  private_class_method :include_guards, :include_bind, :include_values, :common_dir, :worktree_config?,
                       :guard_git_dir, :hooks_path_guard, :submodule_work_tree, :hooks_path_sources,
                       :config_value, :worktree_dirs,
                       :submodule_dirs, :git_dirs_under
end
