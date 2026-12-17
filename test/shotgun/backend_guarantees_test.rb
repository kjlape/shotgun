require_relative "../test_helper"

module Shotgun
  # Backend::Guarantees: which guarantees a launch needs (D4-D6), and the
  # refusal when its backend doesn't keep one.
  class BackendGuaranteesTest < Minitest::Test
    G = Backend::Guarantees
    BASE = {profile: "repo", git: false, masked: false, egress: false, limits_set: false, image_key: nil,
            signing: false}.freeze
    ALWAYS = %i[repo_only_writes no_host_env isolation].freeze

    def required(**overrides)
      G.required(**BASE, **overrides).map(&:guarantee)
    end

    def stub_backend(name, without: [])
      kept = Backend::GUARANTEES.keys - without
      Module.new do
        const_set(:NAME, name)
        define_singleton_method(:guarantees) { kept }
      end
    end

    def test_a_plain_launch_needs_only_the_always_guarantees
      assert_equal ALWAYS, required
    end

    def test_default_limits_and_no_image_key_need_neither_limits_nor_image_contract
      needs = required
      refute_includes needs, :resource_limits
      refute_includes needs, :image_contract
    end

    def test_each_trigger_adds_its_guarantee
      {
        {git: true} => [:ro_host_repo],
        {masked: true} => [:secret_masking],
        {egress: true} => [:egress_allowlist],
        {limits_set: true} => [:resource_limits],
        {image_key: "image"} => [:image_contract],
        {image_key: "containerfile"} => [:image_contract],
        {signing: true} => [:signing_key_delivery],
        {profile: "compose"} => %i[uid_remap nested_engine],
        {profile: "gui"} => [:gui_socket],
        {profile: "gui-compose"} => %i[uid_remap nested_engine gui_socket]
      }.each do |trigger, added|
        assert_equal (ALWAYS + added).sort, required(**trigger).sort, trigger.inspect
      end
    end

    def test_uid_remap_only_for_the_compose_profiles
      assert_includes required(profile: "compose"), :uid_remap
      assert_includes required(profile: "gui-compose"), :uid_remap
      refute_includes required(profile: "repo"), :uid_remap
      refute_includes required(profile: "gui"), :uid_remap
    end

    def test_required_comes_in_guarantees_order_with_causes
      needs = G.required(profile: "gui-compose", git: true, masked: true, egress: true, limits_set: true,
                         image_key: "containerfile", signing: true)
      assert_equal Backend::GUARANTEES.keys, needs.map(&:guarantee)
      causes = needs.to_h { |n| [n.guarantee, n.cause] }
      assert_equal "every launch", causes[:repo_only_writes]
      assert_equal "git mode", causes[:ro_host_repo]
      assert_equal "masked secret files", causes[:secret_masking]
      assert_equal "the egress allowlist", causes[:egress_allowlist]
      assert_equal "resource limits", causes[:resource_limits]
      assert_equal "profile gui-compose", causes[:nested_engine]
      assert_equal ".pi-sandbox containerfile", causes[:image_contract]
      assert_equal "signing = true", causes[:signing_key_delivery]
    end

    def test_compose_on_a_backend_without_a_nested_engine_gets_the_pitch_message
      error = assert_raises(Refused) do
        G.check!(stub_backend("bwrap", without: [:nested_engine]), G.required(**BASE, profile: "compose"))
      end
      assert_equal "profile compose needs a nested container engine, which backend bwrap does not provide",
                   error.message
      assert_equal({"refusal" => "backend_lacks_guarantee", "backend" => "bwrap", "guarantee" => "nested_engine",
                    "missing" => ["nested_engine"]}, error.fields)
    end

    def test_names_the_first_missing_guarantee_and_lists_them_all
      backend = stub_backend("weak", without: %i[signing_key_delivery egress_allowlist isolation])
      needs = G.required(**BASE, egress: true, signing: true)
      error = assert_raises(Refused) { G.check!(backend, needs.reverse) }
      assert_equal "the egress allowlist needs an egress allowlist, which backend weak does not provide",
                   error.message
      assert_equal "egress_allowlist", error.details["guarantee"]
      assert_equal %w[egress_allowlist isolation signing_key_delivery], error.details["missing"]
    end

    def test_a_missing_guarantee_the_launch_does_not_need_is_fine
      assert_nil G.check!(stub_backend("weak", without: %i[nested_engine resource_limits image_contract]),
                          G.required(**BASE))
    end

    def test_podman_refuses_nothing
      everything = G.required(profile: "gui-compose", git: true, masked: true, egress: true, limits_set: true,
                              image_key: "image", signing: true)
      assert_nil G.check!(Backend::Podman, everything)
    end

    def test_every_guarantee_has_a_noun
      assert_equal Backend::GUARANTEES.keys, G::NOUNS.keys
    end
  end
end
