require_relative "error"
require_relative "mask"
require_relative "egress"
require_relative "agent"
require_relative "limits"
require "toml-rb"

class Shotgun::Override
  # git: the granted git capability (slice agent-git-commits): the host repo is
  #   bound read-only and the agent commits in a private per-session clone
  # signing: the granted agent-signing-key capability (slice agent-commit-signing):
  #   hands the session the agent key so its commits are signed; needs git mode
  #   (git = true or the host's --git; Override.resolve, D29); granted by the approval prompt
  # image: a named container image to run instead of the default; not gated
  #   behind an approval prompt (the Containerfile key is the gated one)
  # containerfile: a repo-relative Containerfile to build the image from
  #   (slice sandbox-image-config 02); parsed here, acted on there
  # mask: extra secret patterns to cover (Mask.resolve); narrows, so no approval
  # unmask: patterns exempted from Mask::DEFAULTS; exposes a secret, so it is
  #   part of the approval request
  # egress: the [egress] table (Egress::Config), nil when absent; turning the
  #   allowlist on or narrowing it needs no approval (Egress::Policy#grants)
  # agent: the coding agent to run (Agent::BUILTIN name), nil when absent;
  #   anything but pi forwards that agent's credentials, so it is part of the
  #   approval request unless the host's --agent flag decides instead
  # limits: the [limits] table (Limits.validate!: key → bytes/CPUs/pids), nil
  #   when absent; it can only lower the default limits (Limits.resolve caps
  #   a higher value), so no approval
  Override = Struct.new(:profile, :paths, :git, :image, :containerfile, :mask, :unmask, :egress, :agent,
                        :limits, :signing, keyword_init: true)

  FILENAME = ".pi-sandbox"
  ALLOWED_KEYS = %w[profile paths git image containerfile mask unmask egress agent limits signing].freeze
  VALID_PROFILES = Shotgun::PROFILES

  # Parses ./.pi-sandbox. Missing file → Override.new(profile: nil, paths: [], git: false), no error.
  # Unknown keys, unknown profile values, or malformed TOML → Shotgun::Error with a
  # descriptive message naming the offending key.
  # @param repo_dir [String]
  # @return [Shotgun::Override::Override]
  def self.load(repo_dir)
    path = File.join(repo_dir, FILENAME)
    return Override.new(profile: nil, paths: [], git: false, image: nil, containerfile: nil, mask: [], unmask: [], egress: nil, agent: nil, limits: nil, signing: false) unless File.file?(path)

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

    signing = parsed.fetch(:signing, false)
    raise Shotgun::Error, "#{FILENAME}: signing must be true or false" unless [true, false].include?(signing)

    image = string_key(parsed, :image)
    containerfile = string_key(parsed, :containerfile)
    if image && containerfile
      raise Shotgun::Error, "#{FILENAME}: image and containerfile are mutually exclusive; pick one"
    end

    mask = Shotgun::Mask.validate!(parsed.fetch(:mask, []), "mask")
    unmask = Shotgun::Mask.validate!(parsed.fetch(:unmask, []), "unmask")
    egress = parsed.key?(:egress) ? Shotgun::Egress.validate!(parsed[:egress]) : nil
    agent = string_key(parsed, :agent)
    if agent && !Shotgun::Agent::BUILTIN.key?(agent)
      raise Shotgun::Error, "#{FILENAME}: unknown agent #{agent.inspect} (expected one of: #{Shotgun::Agent::BUILTIN.keys.join(", ")})"
    end

    limits = parsed.key?(:limits) ? Shotgun::Limits.validate!(parsed[:limits]) : nil

    Override.new(profile: profile, paths: paths, git: git, image: image, containerfile: containerfile,
                 mask: mask, unmask: unmask, egress: egress, agent: agent, limits: limits, signing: signing)
  end

  # image/containerfile are strings; an empty string is treated as absent so
  # `image = ""` doesn't produce a broken argv. Types are checked before the
  # mutual-exclusion check so a typo'd number is reported, not silently ignored.
  # @param parsed [Hash]  @param key [Symbol]  @return [String, nil]
  # @raise [Shotgun::Error] when the value is set and not a string
  def self.string_key(parsed, key)
    value = parsed[key]
    return nil if value.nil?
    raise Shotgun::Error, "#{FILENAME}: #{key} must be a string" unless value.is_a?(String)

    value.empty? ? nil : value
  end

  # Single precedence function: the host's --profile (already checked to
  # narrow, Profile.narrowing!) wins over a .pi-sandbox pin, which wins over
  # detection; both compose+gui extra paths and an override compose pin compose.
  # @param detected [String]  @param override [Shotgun::Override::Override]
  # @param profile_flag [String, nil] --profile's value
  # @param git_flag [Boolean] --git: git mode from the host
  # git mode (git = true, or --git) is only offered on the repo profile: the
  # compose and gui layers add their own reach, and git mode's read-only
  # /host layout is untested there, so the combination is refused rather
  # than silently half-applied.
  # @return [Array<String, Array<String>>] [resolved_profile, extra_paths]
  # @raise [Shotgun::Refused] "git_needs_repo_profile" when git mode is asked
  #   for and the resolved profile isn't "repo"
  def self.resolve(detected, override, profile_flag: nil, git_flag: false)
    profile = profile_flag || override.profile || detected
    if (git_flag || override.git) && profile != "repo"
      asked = git_flag ? "--git" : "#{FILENAME}: git = true"
      raise Shotgun::Refused.new("#{asked} needs the repo profile (resolved: #{profile})",
                                 refusal: "git_needs_repo_profile", details: {"profile" => profile})
    end

    # signing needs git mode from either source (D29); --git supplies git
    # mode only, never the signing approval, which Approval.request still asks
    if override.signing && !override.git && !git_flag
      raise Shotgun::Error, "#{FILENAME}: signing = true needs git mode (git = true or --git)"
    end

    [profile, override.paths || []]
  end
end
