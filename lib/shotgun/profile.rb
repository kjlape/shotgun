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
