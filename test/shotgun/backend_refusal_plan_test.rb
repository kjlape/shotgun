require_relative "../test_helper"
require "fileutils"
require "tmpdir"

module Shotgun
  # Plan.for checks the backend's guarantees before Approval.request: a
  # launch its backend can't keep is refused before anything is asked or
  # stored.
  class BackendRefusalPlanTest < Minitest::Test
    FIXTURES = File.expand_path("../fixtures", __dir__)
    COMPOSE = File.join(FIXTURES, "compose-repo")
    PLAIN = File.join(FIXTURES, "plain-repo")

    def setup
      @tmp = File.realpath(Dir.mktmpdir)
      @home = File.join(@tmp, "home")
      FileUtils.mkdir_p(@home)
      @old_home = ENV["HOME"]
      ENV["HOME"] = @home
    end

    def teardown
      ENV["HOME"] = @old_home
      FileUtils.rm_rf(@tmp)
    end

    def stub_backend(without:)
      kept = Backend::GUARANTEES.keys - without
      Module.new do
        const_set(:NAME, "stub")
        define_singleton_method(:guarantees) { kept }
        define_singleton_method(:key_transport) { Backend::Podman.key_transport }
        define_singleton_method(:label) { "stub" }
        # Plan.for renders and summarizes through the backend; the stub
        # borrows podman's rendering and keeps only its reduced guarantees.
        %i[render engine_summary_lines state_summary_line mounts_report].each do |name|
          define_singleton_method(name) { |*args| Backend::Podman.public_send(name, *args) }
        end
      end
    end

    def store
      File.join(@home, Approval::STORE)
    end

    def test_compose_on_a_backend_without_a_nested_engine_is_refused_before_approval
      error = assert_raises(Refused) do
        Plan.for(COMPOSE, [], backend: stub_backend(without: [:nested_engine]))
      end
      assert_equal "backend_lacks_guarantee", error.refusal
      assert_equal "profile compose needs a nested container engine, which backend stub does not provide",
                   error.message
      refute File.exist?(store), "no approval store is written"
    end

    def test_egress_on_a_backend_without_the_allowlist_is_refused
      error = assert_raises(Refused) do
        Plan.for(PLAIN, [], egress: true, backend: stub_backend(without: [:egress_allowlist]))
      end
      assert_equal "backend_lacks_guarantee", error.refusal
      assert_equal "egress_allowlist", error.details["guarantee"]
      refute File.exist?(store), "no approval store is written"
    end

    def test_the_same_launch_without_the_trigger_goes_ahead
      plan = Plan.for(PLAIN, [], backend: stub_backend(without: %i[egress_allowlist nested_engine]))
      assert_equal "repo", plan.profile
    end

    def test_podman_plans_are_unchanged
      default = Plan.for(COMPOSE, [], session_id: "s1")
      podman = Plan.for(COMPOSE, [], session_id: "s1", backend: Backend::Podman)
      assert_equal default.argv, podman.argv
      assert_equal default.summary, podman.summary
    end
  end
end
