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

  # Expands and validates extra host paths.
  # @param repo_dir [String]  @param raw [Array<String>]
  # @return [Array<String>] absolute whitelisted paths
  # @raise [Shotgun::Error] on "$HOME", "", or paths outside the allowed classes
  #   (repo-relative or dotted-home entries like "~/.bundle")
  def self.expand_and_validate(repo_dir, raw)
    home = ENV["HOME"] or raise Shotgun::Error, "paths: HOME is not set"
    home = File.expand_path(home)

    raw.map do |entry|
      raise Shotgun::Error, "paths: empty entry" if entry.strip.empty?

      expanded =
        if entry.start_with?("~")
          "#{home}#{entry[1..]}"
        elsif entry.start_with?("/")
          entry
        else
          File.join(repo_dir, entry)
        end
      abs = File.expand_path(expanded)

      raise Shotgun::Error, "paths: refusing to whitelist the home directory (#{entry.inspect})" if abs == home

      home_ancestor = home.start_with?("#{abs}/")
      raise Shotgun::Error, "paths: refusing to whitelist an ancestor of the home directory (#{entry.inspect})" if home_ancestor

      abs
    end
  end
end
