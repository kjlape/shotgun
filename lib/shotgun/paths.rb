require_relative "error"

class Shotgun::Paths
  # Validates the repo directory before it is mounted read/write at /workspace.
  # Symlinks are resolved so a link to $HOME is caught too.
  # @param repo_dir [String]
  # @raise [Shotgun::Error] if the repo is /, $HOME, or an ancestor of $HOME
  def self.validate_repo(repo_dir)
    home = self.home
    real = File.realpath(repo_dir)
    reason = home_exposure(real, home)
    raise Shotgun::Error, "refusing to mount #{repo_dir.inspect} as the repo: it is #{reason}" if reason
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

  # Credential stores under $HOME that no whitelist may reach, nor any
  # ancestor of one (so "~/.config" is refused because of "~/.config/gh").
  CREDENTIAL_DIRS = %w[
    .ssh .gnupg .aws .azure .kube .docker .password-store .netrc .git-credentials
    .config/gh .config/containers .local/share/keyrings
  ].freeze

  # Expands and validates extra host paths. .pi-sandbox is committed in the
  # repo, so its entries are untrusted: only two forms are allowed.
  #   "tmp/"      repo-relative; must stay inside the repo after symlinks resolve
  #   "~/.bundle" under a dot-directory of $HOME (not a sibling repo), never a
  #               credential store; symlinks (e.g. stow) may point anywhere
  #               that isn't $HOME, an ancestor of it, or a credential store
  # @param repo_dir [String]  @param raw [Array<String>]
  # @return [Array<String>] absolute whitelisted paths, symlinks resolved
  # @raise [Shotgun::Error] on "", absolute paths, "~user", $HOME or its
  #   ancestors, credential stores, or paths escaping the allowed forms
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
      [abs, real].each { |p| refuse_credentials(p, home, entry) }
      real
    end
  end

  def self.refuse_home_exposure(abs, home, entry)
    reason = home_exposure(abs, home) or return
    raise Shotgun::Error, "paths: refusing to whitelist #{reason} (#{entry.inspect})"
  end

  def self.refuse_credentials(abs, home, entry)
    rel = relative_to(abs, home) or return
    hit = CREDENTIAL_DIRS.find { |c| rel == c || rel.start_with?("#{c}/") || c.start_with?("#{rel}/") }
    raise Shotgun::Error, "paths: refusing to whitelist a credential store (#{entry.inspect} reaches ~/#{hit})" if hit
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
