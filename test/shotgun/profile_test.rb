require_relative "../test_helper"

module Shotgun
  class ProfileTest < Minitest::Test
    def facts(compose:, gui:)
      RepoFacts.new(has_compose_file: compose, has_gui_markers: gui, name: "x")
    end

    def test_detection_matrix
      assert_equal "repo", Profile.detect(facts(compose: false, gui: false))
      assert_equal "compose", Profile.detect(facts(compose: true, gui: false))
      assert_equal "gui", Profile.detect(facts(compose: false, gui: true))
      assert_equal "gui-compose", Profile.detect(facts(compose: true, gui: true))
    end

    def test_all_profiles_in_constant
      assert_equal %w[repo compose gui gui-compose], PROFILES
    end
  end
end
