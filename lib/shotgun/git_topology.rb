require "digest"
require_relative "error"
require_relative "paths"

# Host-side check of the workspace's git metadata, for what a mount can't pin.
#
# GitDir.guards binds the repo's own hooks and config read-only, but the rest
# of the workspace (and of a linked worktree's common dir) stays writable, and
# a path that doesn't exist yet can't be bound. So the agent could plant:
#
# - a `commondir` in the repo's git dir (or recreate a linked worktree's
#   `worktrees/<name>` with one), which sends host git to a git dir of the
#   agent's choosing, config and hooks included;
# - a nested repo (`sub/.git`, a `.git` file, a bare repo) or, in a dir with
#   no `.git`, a top-level one, each with its own hooks and core.fsmonitor;
# - a submodule git dir under `.git/modules/` for a gitlink it adds.
#
# verify! refuses a launch whose redirects don't resolve the way git itself
# lays them out; snapshot/review compare the workspace before and after a
# session so the CLI can name everything new. Everything here reads files and
# directory listings — never git, which would run what it is checking — and
# never follows a symlink it finds, or opens anything but a regular file.
#
# The scan walks the whole workspace, pruning nothing but the inside of git
# dirs themselves: skipping node_modules/ or vendor/ would make them the
# place to hide a repo, since the agent picks the names. The cost is one
# directory listing per workspace directory, before and after the session.
class Shotgun::GitTopology
  # Bounds what is kept of a .git file or commondir, which git keeps tiny.
  READ_LIMIT = 64 * 1024

  # entries: {label => fingerprint} for every git entry found, labels relative
  # to the repo (absolute outside it); unreadable: dirs the walk couldn't list
  Snapshot = Struct.new(:entries, :unreadable)

  # The repo's own `.git`, looked at once. kind: :dir, :file, :symlink, or nil
  # when absent. gitdir/common: for a .git file, the absolute git dir it names
  # and the physical common dir that git dir's commondir leads to (each nil
  # when missing or unreadable).
  DotGit = Struct.new(:path, :kind, :gitdir, :common)

  # Refuses to launch on a git dir redirect host git would follow to a git dir
  # the agent could have planted: a `commondir` in a main checkout's .git
  # (git never writes one there), or a linked worktree whose `commondir`
  # doesn't lead back to the common dir that holds its `worktrees/<name>`
  # entry, or whose common dir redirects again. The worktree's .git file is
  # read-only in the sandbox, so where its git dir lives is the anchor; the
  # commondir is resolved physically, as the kernel resolves it for git, so a
  # symlinked `worktrees/` can't pass either.
  # @param repo_dir [String] absolute repo path
  # @return [nil]
  # @raise [Shotgun::Error] naming the file and how to inspect it
  def self.verify!(repo_dir)
    file, problem = redirect_problem(dot_git(repo_dir))
    return nil unless file

    raise Shotgun::Error, "refusing to launch: #{problem}. Inspect it by reading files, e.g. " \
                          "`cat #{file}` and `ls -la #{File.dirname(file)}`, and don't run git in " \
                          "this repo until you have; remove it (or `git worktree repair` from the " \
                          "main checkout) if you didn't put it there"
  end

  # @param repo_dir [String] absolute repo path
  # @return [Snapshot] the workspace's git entries and redirects right now
  def self.snapshot(repo_dir)
    entries = {}
    unreadable = []
    dotgit = dot_git(repo_dir)
    if (st = lstat(dotgit.path))
      entries[".git"] = st.directory? ? "dir" : fingerprint(dotgit.path, st)
    end
    walk(repo_dir, entries, unreadable)
    redirects(dotgit, repo_dir).each { |label, fp| entries[label] = fp unless fp == "-" || fp.empty? }
    module_dirs(dotgit).each { |path| entries[label(path, repo_dir)] = "dir #{gitdir_digest(path)}" }
    Snapshot.new(entries, unreadable)
  end

  # @param before [Snapshot]  @param after [Snapshot]
  # @return [Array<String>] "new: <label>", "changed: <label>",
  #   "removed: <label>" sorted by label, then "unreadable: <dir>" for each
  #   dir the walk could list before but not after
  def self.changes(before, after)
    labels = (before.entries.keys | after.entries.keys).sort
    lines = labels.filter_map do |label|
      was = before.entries[label]
      now = after.entries[label]
      if was.nil? then "new: #{label}"
      elsif now.nil? then "removed: #{label}"
      elsif was != now then "changed: #{label}"
      end
    end
    lines + (after.unreadable - before.unreadable).sort.map { |dir| "unreadable: #{dir}" }
  end

  # What the CLI reports once a session has ended: changes since the launch
  # snapshot, plus the launch-time redirect check run again.
  # @param repo_dir [String]  @param before [Snapshot] taken at launch
  # @return [Array<String>] empty when nothing changed
  def self.review(repo_dir, before)
    lines = changes(before, snapshot(repo_dir))
    _file, problem = redirect_problem(dot_git(repo_dir))
    problem ? lines << "redirect: #{problem}" : lines
  end

  # @param changes [Array<String>] from review
  # @return [Array<String>] the warning to print, empty when nothing changed
  def self.warning_lines(changes)
    return [] if changes.empty?

    ["shotgun: WARNING: the session changed git metadata in the workspace; git run on the host " \
     "in or under these paths could run code the agent planted (hooks, core.fsmonitor, a " \
     "redirected git dir):",
     *changes.map { |line| "  #{line}" },
     "shotgun: don't run git in or under them until you've reviewed them by reading files " \
     "(`cat <dir>/config`, `ls -la <dir>/hooks`, `cat` a .git file or commondir), and remove " \
     "what you didn't create. A change under the repo's own .git or common git dir affects " \
     "every git command in the repo."]
  end

  # @return [DotGit] the repo's .git classified once, for every check below
  def self.dot_git(repo_dir)
    path = File.join(repo_dir, ".git")
    st = lstat(path)
    kind = st && (st.symlink? ? :symlink : st.directory? ? :dir : :file)
    gitdir = gitdir_line(path) if kind == :file
    DotGit.new(path, kind, gitdir, gitdir && common_dir(gitdir))
  end

  # @param dotgit [DotGit]
  # @return [Array(String, String), nil] [file, "<file> <what's wrong>"],
  #   nil when nothing is
  def self.redirect_problem(dotgit)
    case dotgit.kind
    when nil, :symlink then return nil # symlink: GitDir.guards refuses it; git mode leaves the repo read-only
    when :dir then return stray_commondir(dotgit.path, "a main checkout's git dir")
    end

    gitdir = dotgit.gitdir or return nil # malformed: GitDir.mount refuses it
    commondir = File.join(gitdir, "commondir")
    return nil unless lstat(commondir) # a standalone git dir (--separate-git-dir, a submodule)

    text = read_regular(commondir) or return [commondir, "#{commondir} is not a regular file"]
    common = physical(text.strip, gitdir) or
      return [commondir, "#{commondir} points at #{text.strip}, which doesn't exist"]
    parent = File.dirname(gitdir)
    expected = File.basename(parent) == "worktrees" && physical(File.dirname(parent), "/")
    unless common == expected
      return [commondir, "#{commondir} points at #{common}, but this worktree's git dir #{gitdir} " \
                         "belongs to #{expected || "no common dir"}"]
    end

    stray_commondir(common, "a common git dir")
  end

  # @return [Array(String, String), nil]
  def self.stray_commondir(gitdir, what)
    file = File.join(gitdir, "commondir")
    return nil unless lstat(file)

    [file, "#{file} exists, but git never writes one in #{what}; host git would follow it to " \
      "whatever git dir it names"]
  end

  # Where the kernel lands for git: relative to gitdir, `..` taken after
  # symlinks, as the OS resolves it (File.realpath works component by
  # component, so this holds).
  # @return [String, nil] real path, nil when it doesn't exist
  def self.physical(path, base)
    File.realpath(path.start_with?("/") ? path : File.join(base, path))
  rescue SystemCallError
    nil
  end

  # @return [String, nil] the absolute git dir a .git file names
  def self.gitdir_line(dotgit)
    text = read_regular(dotgit) or return nil
    line = text[/\Agitdir: (.+)$/, 1]&.strip or return nil
    File.expand_path(line, File.dirname(dotgit))
  end

  # Label => fingerprint of what redirects the repo's own git dir: its
  # commondir file(s), and for a linked worktree where its git dir and
  # common dir physically are.
  # @return [Hash{String=>String}]
  def self.redirects(dotgit, repo_dir)
    case dotgit.kind
    when nil, :symlink then return {}
    when :dir then return {".git/commondir" => entry_fingerprint(File.join(dotgit.path, "commondir"))}
    end

    gitdir = dotgit.gitdir or return {}
    common = dotgit.common
    found = {
      "#{label(gitdir, repo_dir)} (git dir location)" => physical(gitdir, "/").to_s,
      "#{label(gitdir, repo_dir)}/commondir" => entry_fingerprint(File.join(gitdir, "commondir")),
      "#{label(gitdir, repo_dir)} (common dir location)" => common.to_s
    }
    found["#{label(common, repo_dir)}/commondir"] = entry_fingerprint(File.join(common, "commondir")) if common
    found
  end

  # @return [String, nil] the physical common dir a linked worktree's git dir names
  def self.common_dir(gitdir)
    text = read_regular(File.join(gitdir, "commondir")) or return nil
    physical(text.strip, gitdir)
  end

  # Submodule git dirs (`<git dir>/modules/<name>`, names may hold slashes,
  # nested ones under `<module>/modules/`) of the repo's own git dir and,
  # for a linked worktree, its common dir. `git submodule update` reuses one
  # it finds, hooks and all, for a gitlink the agent could add.
  # @return [Array<String>] absolute paths
  def self.module_dirs(dotgit)
    roots = case dotgit.kind
            when :dir then [dotgit.path]
            when :file then [dotgit.gitdir, dotgit.common].compact
            else return []
            end
    stack = roots.uniq.map { |root| File.join(root, "modules") }
    found = []
    until stack.empty?
      dir = stack.pop
      children = begin
        Dir.children(dir)
      rescue SystemCallError
        next
      end
      if git_dir?(dir, children)
        found << dir
        stack << File.join(dir, "modules")
        next
      end
      children.each do |name|
        path = File.join(dir, name)
        stack << path if lstat(path)&.directory?
      end
    end
    found.sort
  end

  # Lists every workspace dir once, recording each entry named .git (dir,
  # file or symlink) and each bare-repo-shaped dir, without descending into
  # either or following symlinks. The top-level .git is the caller's.
  def self.walk(repo_dir, entries, unreadable)
    stack = [""]
    until stack.empty?
      rel = stack.pop
      dir = rel.empty? ? repo_dir : File.join(repo_dir, rel)
      children = begin
        Dir.children(dir)
      rescue Errno::EACCES, Errno::EPERM
        unreadable << rel
        next
      rescue SystemCallError
        next
      end
      if !rel.empty? && git_dir?(dir, children)
        entries["#{rel} (bare git dir)"] = "dir #{gitdir_digest(dir)}"
        next
      end
      children.each do |name|
        child = rel.empty? ? name : File.join(rel, name)
        path = File.join(repo_dir, child)
        st = lstat(path) or next
        if name == ".git"
          entries[child] = fingerprint(path, st) unless rel.empty?
        elsif st.directory?
          stack << child
        end
      end
    end
  end

  # Git's own test for "this is a git dir": HEAD, objects/ and refs/.
  def self.git_dir?(dir, children)
    %w[HEAD objects refs].all? { |name| children.include?(name) } &&
      lstat(File.join(dir, "HEAD"))&.file?
  end

  # @return [String] what the entry is, with what git would read from it
  def self.fingerprint(path, st)
    if st.symlink? then "symlink #{File.readlink(path)}"
    elsif st.file? then "file #{read_regular(path)}"
    elsif st.directory? then "dir #{gitdir_digest(path)}"
    else "other #{st.ftype}"
    end
  rescue SystemCallError
    "unreadable"
  end

  # Digest of what in a git dir can make host git run code or look
  # elsewhere: config, config.worktree, commondir and every hook.
  def self.gitdir_digest(dir)
    digest = Digest::SHA256.new
    %w[config config.worktree commondir].each { |name| digest << "#{name}\0#{entry_fingerprint(File.join(dir, name))}\0" }
    hooks = File.join(dir, "hooks")
    digest << "hooks\0#{entry_fingerprint(hooks)}\0"
    if lstat(hooks)&.directory?
      (Dir.children(hooks) rescue []).sort.each do |name|
        digest << "#{name}\0#{entry_fingerprint(File.join(hooks, name))}\0"
      end
    end
    digest.hexdigest
  end

  # @return [String] "-" missing, "l:<target>", "f:<sha256>", or the file type
  def self.entry_fingerprint(path)
    st = lstat(path) or return "-"
    return "l:#{File.readlink(path)}" if st.symlink?
    return st.ftype unless st.file?

    content = read_regular(path, nil)
    content ? "f:#{Digest::SHA256.hexdigest(content)}" : "unreadable"
  rescue SystemCallError
    "unreadable"
  end

  # Opens without following a symlink or blocking on a FIFO, and reads only
  # a regular file.
  # @return [String, nil]
  def self.read_regular(path, limit = READ_LIMIT)
    File.open(path, File::RDONLY | File::NONBLOCK | File::NOFOLLOW) do |f|
      f.stat.file? ? (f.read(limit) || "") : nil
    end
  rescue SystemCallError
    nil
  end

  def self.lstat(path)
    File.lstat(path)
  rescue SystemCallError
    nil
  end

  # @return [String] path relative to the repo, or absolute outside it
  def self.label(path, repo_dir)
    Shotgun::Paths.relative_to(path, repo_dir) || path
  end

  private_class_method :redirect_problem, :stray_commondir, :physical, :gitdir_line, :redirects,
                       :common_dir, :dot_git, :module_dirs, :walk, :git_dir?, :fingerprint, :gitdir_digest,
                       :entry_fingerprint, :read_regular, :lstat, :label
end
