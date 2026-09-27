module Shotgun
  PROFILES = %w[repo compose gui gui-compose].freeze

  # has_compose_file: a compose file or a container build file (Containerfile/Dockerfile)
  # has_gui_markers: desktop entry, GUI-framework manifest, or app-bundle marker
  RepoFacts = Struct.new(:has_compose_file, :has_gui_markers, :name, keyword_init: true)

  class Profile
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
