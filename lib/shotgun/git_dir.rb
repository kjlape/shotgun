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
  # @return [Array(String, String), nil] [host, container] bind, or nil when
  #   .git is a directory, absent, or points inside the repo
  # @raise [Shotgun::Error] on a malformed .git file or a git dir that would
  #   expose $HOME or a protected path
  def self.mount(repo_dir)
    dotgit = File.join(repo_dir, ".git")
    return nil unless File.file?(dotgit)

    gitdir = File.read(dotgit)[/\Agitdir: (.+)$/, 1]&.strip or
      raise Shotgun::Error, "#{dotgit}: expected a \"gitdir: <path>\" line"
    host_gitdir = File.expand_path(gitdir, repo_dir)
    container_gitdir = File.expand_path(gitdir, WORKSPACE)

    commondir = File.join(host_gitdir, "commondir")
    common = File.file?(commondir) ? File.read(commondir).strip : "."
    host = File.expand_path(common, host_gitdir)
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

    [real, File.expand_path(common, container_gitdir)]
  end
end
