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

    # --profile only narrows: allowed when the requested profile gains no
    # grant over the detected one, refused (never approved) otherwise
    def test_narrowing_allows_dropping_grants_and_refuses_gaining_one
      {%w[compose repo] => true, %w[gui repo] => true, %w[gui-compose gui] => true,
       %w[gui-compose compose] => true, %w[gui-compose repo] => true, %w[repo repo] => true,
       %w[compose compose] => true,
       %w[repo compose] => false, %w[repo gui] => false, %w[compose gui] => false,
       %w[gui compose] => false, %w[compose gui-compose] => false}.each do |(detected, requested), ok|
        if ok
          assert_equal requested, Profile.narrowing!(requested, detected), "#{detected} → #{requested}"
        else
          error = assert_raises(Refused, "#{detected} → #{requested}") { Profile.narrowing!(requested, detected) }
          assert_equal "profile_widening", error.refusal
          assert_equal({"refusal" => "profile_widening", "profile" => requested, "detected_profile" => detected},
                       error.fields)
          assert_match(/--profile #{requested} is wider than the detected profile #{detected}/, error.message)
        end
      end
    end

    def test_narrowing_refuses_an_unknown_or_empty_name
      assert_match(/--profile: unknown profile "docker" \(expected one of: repo, compose, gui, gui-compose\)/,
                   assert_raises(Error) { Profile.narrowing!("docker", "compose") }.message)
      assert_match(/--profile: needs a profile/, assert_raises(Error) { Profile.narrowing!("", "repo") }.message)
    end

    def test_not_allowed_carries_its_refusal_fields
      error = Profile::NotAllowed.new("x", profile: "compose", allowed: %w[repo])
      assert_equal({"refusal" => "profile_not_allowed", "profile" => "compose", "allowed_profiles" => %w[repo]},
                   error.fields)
    end
  end
end
