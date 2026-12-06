require_relative "error"

module Shotgun
  PROFILES = %w[repo compose gui gui-compose].freeze

  # has_compose_file: a compose file or a container build file (Containerfile/Dockerfile)
  # has_gui_markers: desktop entry, GUI-framework manifest, or app-bundle marker
  # compose_markers / gui_markers: the repo-relative files behind each flag,
  #   shown when a profile change needs approval (nil when built by hand)
  RepoFacts = Struct.new(:has_compose_file, :has_gui_markers, :name, :compose_markers, :gui_markers,
                         keyword_init: true)

  class Profile
    # What each profile grants beyond `repo`, the one place "wider" is defined.
    # Profile files live in the writable /workspace, so the agent can steer
    # detection; a change that gains a grant needs the user's approval
    # (Approval.check), a change that only drops grants is recorded silently.
    #   nested_engine: compose's in-sandbox podman — seccomp=unconfined,
    #                  unmask=all, /dev/fuse, /dev/net/tun
    #   wayland:       the host compositor socket (input, clipboard, surfaces)
    # compose and gui each grant something the other lacks, so a change
    # between them is wider in both directions.
    GRANTS = {
      "repo" => [],
      "compose" => [:nested_engine],
      "gui" => [:wayland],
      "gui-compose" => [:nested_engine, :wayland]
    }.freeze

    # @param from [String] one of PROFILES  @param to [String] one of PROFILES
    # @return [Array<Symbol>] the GRANTS that `to` has and `from` lacks
    def self.gained(from, to)
      GRANTS.fetch(to) - GRANTS.fetch(from)
    end

    # @param from [String]  @param to [String]
    # @return [Boolean] whether moving from `from` to `to` gains any grant
    def self.wider?(from, to)
      gained(from, to).any?
    end

    # A supervisor's --allow-profiles: the launch is refused (exit 2) when the
    # resolved profile (detected, or pinned by .pi-sandbox) is not in the
    # set. Only ever restricts; nothing here can widen a launch.
    class NotAllowed < Shotgun::Refused
      attr_reader :profile, :allowed

      def initialize(message, profile:, allowed:)
        super(message, refusal: "profile_not_allowed",
                       details: {"profile" => profile, "allowed_profiles" => allowed})
        @profile = profile
        @allowed = allowed
      end
    end

    FLAG = "--profile"

    # A supervisor's --profile: pins the profile from the host, which needs
    # no approval as long as it only narrows. "Narrower" is GRANTS: the
    # requested profile may not gain a grant the detected one lacks, so the
    # order is repo < compose, gui < gui-compose (compose and gui are not
    # comparable). Detection is the baseline, not a .pi-sandbox pin: a pin
    # wider than detection is a grant only an approval gives, so the flag
    # can never reach it; widening stays .pi-sandbox plus approval.
    # @param requested [String] the flag's value
    # @param detected [String] Profile.detect's result
    # @return [String] requested
    # @raise [Shotgun::Error] on an unknown or empty profile name
    # @raise [Shotgun::Refused] "profile_widening" when requested gains a grant
    def self.narrowing!(requested, detected)
      unless PROFILES.include?(requested)
        raise Shotgun::Error, "#{FLAG}: #{requested.to_s.empty? ? "needs a profile" : "unknown profile #{requested.inspect}"} " \
                              "(expected one of: #{PROFILES.join(", ")})"
      end
      return requested unless wider?(detected, requested)

      raise Shotgun::Refused.new("#{FLAG} #{requested} is wider than the detected profile #{detected} " \
                                 "(it would add #{gained(detected, requested).join(", ")}); #{FLAG} only narrows, " \
                                 "pin a wider profile in .pi-sandbox and approve it; not launching",
                                 refusal: "profile_widening",
                                 details: {"profile" => requested, "detected_profile" => detected})
    end

    # Parses --allow-profiles values: each a comma-separated list of PROFILES.
    # Several flags intersect (a later flag can only narrow an earlier one),
    # so a wrapper adding its own restriction can never undo the caller's.
    # @param values [Array<String>] one entry per --allow-profiles flag
    # @return [Array<String>, nil] the allowed profiles in PROFILES order;
    #   nil when no flag was given (no restriction)
    # @raise [Shotgun::Error] on an unknown or empty profile name, or when
    #   the intersection is empty
    def self.allowed(values)
      return nil if values.nil? || values.empty?

      sets = values.map do |value|
        names = value.to_s.split(",", -1).map(&:strip)
        if names.empty? || names.any?(&:empty?)
          raise Shotgun::Error, "--allow-profiles needs a comma-separated list of: #{PROFILES.join(", ")}"
        end
        unknown = names - PROFILES
        unless unknown.empty?
          raise Shotgun::Error, "--allow-profiles: unknown profile #{unknown.first.inspect} " \
                                "(expected one of: #{PROFILES.join(", ")})"
        end
        names
      end
      allowed = PROFILES.select { |p| sets.all? { |set| set.include?(p) } }
      raise Shotgun::Error, "--allow-profiles: the flags given allow no profile at all" if allowed.empty?

      allowed
    end

    # Refuses a resolved profile outside the allowed set.
    # @param profile [String] the resolved profile
    # @param allowed [Array<String>, nil] from allowed; nil: anything goes
    # @param why [String, nil] where the profile came from, for the message
    # @return [void]
    # @raise [NotAllowed]
    def self.restrict!(profile, allowed, why: nil)
      return if allowed.nil? || allowed.include?(profile)

      raise NotAllowed.new("profile #{profile}#{" (#{why})" if why} is not allowed by " \
                           "--allow-profiles #{allowed.join(",")}; not launching",
                           profile: profile, allowed: allowed)
    end

    # Detect maps facts to a profile. Both compose+gui → "gui-compose"; neither → "repo".
    # @param facts [RepoFacts]
    # @return [String] one of PROFILES
    def self.detect(facts)
      case [facts.has_compose_file, facts.has_gui_markers]
      in [true, true] then "gui-compose"
      in [true, false] then "compose"
      in [false, true] then "gui"
      in [false, false] then "repo"
      end
    end
  end
end
