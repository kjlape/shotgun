require_relative "error"
require "toml-rb"

class Shotgun::Override
  Override = Struct.new(:profile, :paths, keyword_init: true)

  FILENAME = ".pi-sandbox"
  ALLOWED_KEYS = %w[profile paths].freeze
  VALID_PROFILES = Shotgun::PROFILES

  # Parses ./.pi-sandbox. Missing file → Override.new(profile: nil, paths: []), no error.
  # Unknown keys, unknown profile values, or malformed TOML → Shotgun::Error with a
  # descriptive message naming the offending key.
  # @param repo_dir [String]
  # @return [Shotgun::Override::Override]
  def self.load(repo_dir)
    path = File.join(repo_dir, FILENAME)
    return Override.new(profile: nil, paths: []) unless File.file?(path)

    begin
      parsed = TomlRB.load_file(path, symbolize_keys: true)
    rescue TomlRB::ParseError => e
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

    Override.new(profile: profile, paths: paths)
  end

  # Single precedence function: override wins over detection; both compose+gui extra
  # paths and an override compose pin compose.
  # @param detected [String]  @param override [Shotgun::Override::Override]
  # @return [Array<String, Array<String>>] [resolved_profile, extra_paths]
  def self.resolve(detected, override)
    [override.profile || detected, override.paths || []]
  end
end
