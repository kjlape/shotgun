require_relative "error"

class Shotgun::Paths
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
