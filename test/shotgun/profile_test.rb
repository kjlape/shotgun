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

    def test_allowed_is_nil_without_a_flag
      assert_nil Profile.allowed([])
      assert_nil Profile.allowed(nil)
    end

    def test_allowed_parses_a_list_in_profiles_order
      assert_equal %w[repo gui], Profile.allowed(["gui, repo"])
    end

    def test_allowed_intersects_repeated_flags_so_a_later_one_only_narrows
      assert_equal %w[repo], Profile.allowed(["repo,compose", "repo,gui"])
      assert_equal %w[repo], Profile.allowed(["repo", "repo,compose,gui,gui-compose"])
    end

    def test_allowed_refuses_unknown_empty_and_disjoint
      assert_raises(Shotgun::Error) { Profile.allowed(["repo,docker"]) }
      assert_raises(Shotgun::Error) { Profile.allowed([""]) }
      assert_raises(Shotgun::Error) { Profile.allowed(["repo,"]) }
      error = assert_raises(Shotgun::Error) { Profile.allowed(%w[repo compose]) }
      assert_match(/allow no profile/, error.message)
    end

    def test_restrict_passes_an_allowed_profile_and_anything_without_a_set
      assert_nil Profile.restrict!("repo", %w[repo])
      assert_nil Profile.restrict!("gui-compose", nil)
    end

    def test_restrict_refuses_with_the_profile_and_set
      error = assert_raises(Profile::NotAllowed) { Profile.restrict!("compose", %w[repo], why: "detected from compose.yml") }
      assert_equal "compose", error.profile
      assert_equal %w[repo], error.allowed
      assert_equal "profile compose (detected from compose.yml) is not allowed by --allow-profiles repo; not launching",
                   error.message
    end
  end
end
