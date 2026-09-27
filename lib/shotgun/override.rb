require_relative "error"
require "toml-rb"

class Shotgun::Override
  # git: the granted git capability (slice agent-git-commits): the host repo is
  #   bound read-only and the agent commits in a private per-session clone
  Override = Struct.new(:profile, :paths, :git, keyword_init: true)

  FILENAME = ".pi-sandbox"
  ALLOWED_KEYS = %w[profile paths git].freeze
  VALID_PROFILES = Shotgun::PROFILES

  # Parses ./.pi-sandbox. Missing file → Override.new(profile: nil, paths: [], git: false), no error.
  # Unknown keys, unknown profile values, or malformed TOML → Shotgun::Error with a
  # descriptive message naming the offending key.
  # @param repo_dir [String]
  # @return [Shotgun::Override::Override]
  def self.load(repo_dir)
    path = File.join(repo_dir, FILENAME)
    return Override.new(profile: nil, paths: [], git: false) unless File.file?(path)

    begin
      parsed = TomlRB.load_file(path, symbolize_keys: true)
    rescue TomlRB::Error => e
      raise Shotgun::Error, "#{FILENAME}: malformed TOML: #{e.message}"
    end

    unknown = parsed.keys.reject { |k| ALLOWED_KEYS.include?(k.to_s) }
    unless unknown.empty?
      raise Shotgun::Error, "#{FILENAME}: unknown key(s): #{unknown.map(&:to_s).join(", ")}"
    end

    profile = parsed[:profile]
    if profile && !VALID_PROFILES.include?(profile)
      raise Shotgun::Error, "#{FILENAME}: unknown profile #{profile.inspect} (expected one of: #{VALID_PROFILES.join(", ")})"
    end

    paths = parsed[:paths] || []
    unless paths.is_a?(Array) && paths.all?(String)
      raise Shotgun::Error, "#{FILENAME}: paths must be an array of strings"
    end

    # a TOML boolean only: "yes" or 1 is more likely a typo than a grant, and
    # a grant has to be unambiguous before it reaches the approval prompt
    git = parsed.fetch(:git, false)
    raise Shotgun::Error, "#{FILENAME}: git must be true or false" unless [true, false].include?(git)

    Override.new(profile: profile, paths: paths, git: git)
  end

  # Single precedence function: override wins over detection; both compose+gui extra
  # paths and an override compose pin compose.
  # @param detected [String]  @param override [Shotgun::Override::Override]
  # git = true is only offered on the repo profile: the compose and gui layers
  # add their own reach, and git mode's read-only /host layout is untested
  # there, so the combination is refused rather than silently half-applied.
  # @return [Array<String, Array<String>>] [resolved_profile, extra_paths]
  # @raise [Shotgun::Error] when override.git and the resolved profile isn't "repo"
  def self.resolve(detected, override)
    profile = override.profile || detected
    if override.git && profile != "repo"
      raise Shotgun::Error, "#{FILENAME}: git = true needs the repo profile (resolved: #{profile})"
    end

    [profile, override.paths || []]
  end
end
