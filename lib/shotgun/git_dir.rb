require "fileutils"
require_relative "error"
require_relative "paths"

class Shotgun::GitDir
  WORKSPACE = "/workspace"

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
  # @raise [Shotgun::Error] on a malformed .git file or a git dir that would
  #   expose $HOME or a protected path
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

    [real, container]
  end

  # Host git runs code the git dir names: hooks, and config keys such as
  # core.fsmonitor, core.hooksPath, or the filter/diff drivers info/attributes
  # would need. Those are bound read-only over the writable mounts, so nothing
  # the agent plants runs on the user's next host `git status`. .git itself is
  # bound too (read-only when it is a worktree's file): a mount point can't be
  # renamed or replaced, so the agent can't swap in a git dir of its own.
  # config.worktree counts only under extensions.worktreeConfig, which the
  # read-only config fixes. Each existing submodule git dir, nested ones
  # included, gets the same hooks/config guards. Missing hooks dirs and config files are created
  # on the host first; podman can't bind a missing source. The binds carry no
  # SELinux label: the repo's :Z or the common dir's :z already covers them.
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

    guards.concat(guard_git_dir(host, container))
    submodule_dirs(host).each do |dir|
      guards.concat(guard_git_dir(dir, File.join(container, Shotgun::Paths.relative_to(dir, host))))
    end
    guards
  end

  # The read-only hooks, config and (under extensions.worktreeConfig)
  # config.worktree binds for one git dir, creating any that are missing.
  def self.guard_git_dir(host, container)
    FileUtils.mkdir_p(File.join(host, "hooks"))
    FileUtils.touch(File.join(host, "config"))
    guards = [
      [File.join(host, "hooks"), File.join(container, "hooks"), "ro"],
      [File.join(host, "config"), File.join(container, "config"), "ro"]
    ]
    return guards unless worktree_config?(File.join(host, "config"))

    [host, *worktree_dirs(host)].each do |dir|
      target = File.join(container, Shotgun::Paths.relative_to(dir, host), "config.worktree")
      FileUtils.touch(File.join(dir, "config.worktree"))
      guards << [File.join(dir, "config.worktree"), target, "ro"]
    end
    guards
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

  private_class_method :common_dir, :worktree_config?, :guard_git_dir, :worktree_dirs,
                       :submodule_dirs, :git_dirs_under
end
