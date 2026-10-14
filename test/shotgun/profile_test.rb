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

    def test_wider_is_defined_by_grants
      {%w[repo compose] => true, %w[repo gui] => true, %w[repo gui-compose] => true,
       %w[compose gui-compose] => true, %w[gui gui-compose] => true,
       %w[compose gui] => true, %w[gui compose] => true,
       %w[compose repo] => false, %w[gui repo] => false, %w[gui-compose compose] => false,
       %w[gui-compose gui] => false, %w[gui-compose repo] => false, %w[repo repo] => false}.each do |(from, to), wider|
        assert_equal wider, Profile.wider?(from, to), "#{from} → #{to}"
      end
    end

    def test_every_profile_has_grants
      assert_equal PROFILES, Profile::GRANTS.keys
    end

    def test_all_profiles_in_constant
      assert_equal %w[repo compose gui gui-compose], PROFILES
    end
  end
end
