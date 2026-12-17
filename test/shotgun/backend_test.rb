require_relative "../test_helper"
require "minitest/mock"

class Shotgun::BackendTest < Minitest::Test
  Backend = Shotgun::Backend
  Podman = Shotgun::Backend::Podman

  Status = Struct.new(:ok) do
    def success? = ok
  end

  def test_fetch_knows_only_podman
    assert_same Podman, Backend.fetch!("podman")
    assert_same Podman, Backend.fetch!(Backend::DEFAULT)
    assert_equal({"podman" => Podman}, Backend.registry)
    assert_equal [Podman], Backend.all
  end

  def test_fetch_refuses_an_unknown_name
    ["bwrap", ""].each do |name|
      error = assert_raises(Shotgun::Error) { Backend.fetch!(name) }
      assert_equal %(unknown backend "#{name}" (available: podman)), error.message
      refute_kind_of Backend::Unavailable, error
    end
  end

  def test_name_of_reads_a_record_without_a_backend_as_podman
    assert_equal "podman", Backend.name_of({})
    assert_equal "podman", Backend.name_of({"backend" => nil})
    assert_equal "x", Backend.name_of({"backend" => {"name" => "x"}})
  end

  def test_name_of_reads_a_malformed_backend_as_podman
    ["bwrap", ["bwrap"], 1, {"name" => 1}, {"name" => ["bwrap"]}, {}].each do |backend|
      assert_equal "podman", Backend.name_of({"backend" => backend}), backend.inspect
    end
  end

  def test_for_session_refuses_a_backend_this_shotgun_does_not_have
    record = {"id" => "s1", "backend" => {"name" => "bwrap"}}
    error = assert_raises(Backend::Unavailable) { Backend.for_session!(record) }
    assert_equal "session s1 was started on backend bwrap, which is not available: " \
                 "this shotgun has no backend named bwrap", error.message
  end

  def test_for_session_resolves_by_name_without_asking_the_engine
    # stop, deliver and clean must run exactly today's podman commands (D14)
    probe = ->(*) { flunk "for_session! must not run podman --version" }
    Podman.stub(:availability, probe) do
      assert_same Podman, Backend.for_session!({"id" => "s2"})
      assert_same Podman, Backend.for_session!({"id" => "s3", "backend" => {"name" => "podman"}})
    end
  end

  def test_unavailable_session_words_d9s_refusal
    assert_equal "session s4 was started on backend podman, which is not available: podman is not installed",
                 Backend.unavailable_session({"id" => "s4"}, "podman is not installed")
    assert_equal "session s5 was started on backend bwrap, which is not available: gone",
                 Backend.unavailable_session({"id" => "s5", "backend" => {"name" => "bwrap"}}, "gone")
  end

  def test_listing_names_availability_and_every_guarantee_wrapped
    up = Backend.listing(Podman, Backend::Availability.new(ok: true, version: "6.1"), width: 8)
    assert_equal "podman     available   rootless 6.1", up.first
    assert_equal "  keeps: repo-only writes, read-only host repo (git mode), secret masking,", up[1]
    assert(up.all? { |line| line.size <= Backend::LISTING_WIDTH })
    assert_equal Backend::GUARANTEES.values.join(", "), up.drop(1).map { |l| l.sub(/\A  keeps:/, "").strip }.join(" ")
    down = Backend.listing(Podman, Backend::Availability.new(ok: false, reason: "podman is not installed"))
    assert_equal "podman   not available   podman is not installed", down.first
    assert_equal up.drop(1), down.drop(1), "what it keeps is listed either way"
  end

  def test_available_passes_or_raises_the_launch_message
    Podman.stub(:availability, Backend::Availability.new(ok: true, version: "6.1")) do
      assert_same Podman, Backend.available!(Podman)
    end
    Podman.stub(:availability, Backend::Availability.new(ok: false, reason: "podman is not installed")) do
      error = assert_raises(Backend::Unavailable) { Backend.available!(Podman) }
      assert_equal "backend podman is not available: podman is not installed", error.message
    end
  end

  def test_podman_availability_from_its_version
    seen = []
    run = lambda do |argv|
      seen << argv
      ["podman version 6.1.4\n", Status.new(true)]
    end
    availability = Podman.availability(run: run)
    assert availability.ok
    assert_equal "6.1", availability.version
    assert_nil availability.reason
    assert_equal [["podman", "--version"]], seen, "no podman subcommand but --version (D14)"
  end

  def test_podman_availability_without_podman
    availability = Podman.availability(run: ->(_argv) { raise Errno::ENOENT, "podman" })
    refute availability.ok
    assert_equal "podman is not installed", availability.reason
  end

  def test_podman_availability_when_version_fails
    availability = Podman.availability(run: ->(_argv) { ["boom\n", Status.new(false)] })
    refute availability.ok
    assert_equal "podman --version failed: boom", availability.reason
  end

  def test_podman_identity
    assert_equal "podman", Podman::NAME
    assert_equal "Shotgun::Backend::Podman", Podman.name, "Module#name is not shadowed"
    assert_equal "podman (rootless)", Podman.label
  end

  def test_podman_keeps_every_guarantee
    assert_equal 12, Backend::GUARANTEES.size
    assert_equal Backend::GUARANTEES.keys, Podman.guarantees
    assert_equal %i[repo_only_writes ro_host_repo secret_masking egress_allowlist resource_limits uid_remap
                    image_contract nested_engine gui_socket no_host_env isolation signing_key_delivery],
                 Backend::GUARANTEES.keys
  end

  def test_podman_key_transport_and_record
    assert_same Shotgun::KeyTransport::PodmanSecret, Podman.key_transport
    assert_equal({"name" => "podman", "sandbox" => "shotgun-ab12cd34", "workspace" => nil},
                 Podman.record(sandbox: "shotgun-ab12cd34", workspace: nil))
  end
end
