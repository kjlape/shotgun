require_relative "../test_helper"
require "minitest/mock"
require "date"
require "fileutils"
require "json"
require "tmpdir"

# The Podman backend's launch steps, with podman faked: prepare_image,
# with_session_resources (key copy, then egress), classify and the
# launch_failed message. The CLI's launch path calls only these; the
# cli_lifecycle/cli_state/cli_signing_launch tests pin the podman commands
# end to end.
class Shotgun::BackendPodmanRunTest < Minitest::Test
  Podman = Shotgun::Backend::Podman
  ID = "20261205-090000-abcd"
  FakePlan = Struct.new(:argv, :image, :containerfile, :repo_dir, :egress, :signing, keyword_init: true)

  # Records every call; answers success.
  class FakePodman
    attr_reader :calls

    def initialize
      @calls = []
    end

    def call(args, stdin = nil)
      @calls << [args, stdin]
      ["", true]
    end
  end

  def setup
    @saved = ENV.to_h.slice("SHOTGUN_NO_LAUNCH", "HOME")
    ENV.delete("SHOTGUN_NO_LAUNCH")
    @tmp = Dir.mktmpdir
  end

  def teardown
    %w[SHOTGUN_NO_LAUNCH HOME].each { |k| @saved.key?(k) ? ENV[k] = @saved[k] : ENV.delete(k) }
    FileUtils.rm_rf(@tmp)
  end

  def plan(**fields)
    FakePlan.new(argv: ["run", "--rm", "tag:1", "sh"], image: "tag:1", repo_dir: "/r", **fields)
  end

  def test_sandbox_name_is_runners
    assert_match(/\Ashotgun-\h{8}\z/, Podman.sandbox_name)
  end

  def test_prepare_image_in_a_dry_run_is_the_plans_argv
    ENV["SHOTGUN_NO_LAUNCH"] = "1"
    p = plan(containerfile: {path: "/r/Containerfile", digest: "d"})
    Shotgun::Images.stub(:build, ->(*) { flunk "built in a dry run" }) do
      assert_same p.argv, Podman.prepare_image(p)
    end
  end

  def test_prepare_image_pins_a_built_id_into_the_tags_slot
    p = plan(containerfile: {path: "/r/Containerfile", digest: "d"})
    seen = nil
    build = lambda do |repo, path, approved:|
      seen = [repo, path, approved]
      "sha256:abc"
    end
    Shotgun::Images.stub(:build, build) do
      assert_equal ["run", "--rm", "sha256:abc", "sh"], Podman.prepare_image(p)
    end
    assert_equal ["/r", "/r/Containerfile", {path: "/r/Containerfile", digest: "d"}], seen
    assert_equal ["run", "--rm", "tag:1", "sh"], p.argv
  end

  def test_prepare_image_pulls_a_named_image
    pulled = []
    p = plan
    Shotgun::Images.stub(:ensure_pulled, ->(image) { pulled << image }) do
      assert_same p.argv, Podman.prepare_image(p)
    end
    assert_equal ["tag:1"], pulled
  end

  def test_with_session_resources_in_a_dry_run_creates_nothing
    ENV["SHOTGUN_NO_LAUNCH"] = "1"
    podman = FakePodman.new
    p = plan(egress: Struct.new(:enabled).new(true), signing: Object.new)
    got = Podman.with_session_resources(p, ID, p.argv, podman: podman) { |argv| argv }
    assert_same p.argv, got
    assert_empty podman.calls
  end

  def test_egress_pins_the_address_and_stops_the_proxy_when_the_block_raises
    proxy = Shotgun::Egress::Proxy.new(network: "n", container: "c", address: "10.0.0.2")
    argv = ["run", *Shotgun::Egress::PROXY_VARS.flat_map { |v| ["-e", "#{v}=http://#{Shotgun::Egress::PLACEHOLDER}:#{Shotgun::Egress::PORT}"] }, "tag:1"]
    p = plan(argv: argv, egress: Struct.new(:enabled).new(true))
    stopped = []
    yielded = nil
    Shotgun::Egress.stub(:start, ->(_policy, image:) { image == Shotgun::Launch::DEFAULT_IMAGE ? proxy : flunk }) do
      Shotgun::Egress.stub(:stop, ->(pr) { stopped << pr; ["refused: x"] }) do
        assert_output(nil, /refused: x/) do
          assert_raises(RuntimeError) do
            Podman.with_session_resources(p, ID, argv) { |a| yielded = a; raise "boom" }
          end
        end
      end
    end
    assert_equal Shotgun::Egress.pin(argv, "10.0.0.2"), yielded
    assert_includes yielded, "#{Shotgun::Egress::PROXY_VARS.first}=http://10.0.0.2:#{Shotgun::Egress::PORT}"
    assert_equal [proxy], stopped
  end

  def test_signing_creates_the_secret_before_the_block_and_removes_it_after
    home = File.realpath(@tmp)
    ENV["HOME"] = home
    key = write_store(home)
    podman = FakePodman.new
    p = plan(signing: key)
    during = nil
    Podman.with_session_resources(p, ID, p.argv, podman: podman) { during = podman.calls.map(&:first) }
    secret = Shotgun::KeyTransport::PodmanSecret.name(ID)
    create = ["secret", "create", "--label", "#{Shotgun::Session::LABEL}=#{ID}", secret, "-"]
    assert_includes during, create
    after = podman.calls.map(&:first).drop(during.size)
    assert(after.any? { |args| args.first(2) == %w[secret rm] && args.include?(secret) }, after.inspect)
  end

  def test_classify_and_message_keep_todays_launch_failed
    assert_equal ["launch_failed", 3], Podman.classify(125, stop: nil, interrupted: false)
    assert_equal Shotgun::Lifecycle.classify(0, stop: nil, interrupted: false),
                 Podman.classify(0, stop: nil, interrupted: false)
    assert_equal "podman run exited 125", Podman.launch_failed_message(125)
  end

  private

  def write_store(home)
    dir = Shotgun::Signing.dir(home)
    FileUtils.mkdir_p(dir)
    File.binwrite(Shotgun::Signing.private_key_path(home), "-----BEGIN OPENSSH PRIVATE KEY-----\nx\n")
    File.write(File.join(dir, Shotgun::Signing::META),
               JSON.generate("fingerprint" => "SHA256:planned", "public_key" => "ssh-ed25519 AAAA agent",
                             "name" => "a", "email" => "a@b", "created" => Date.today.iso8601,
                             "expires" => (Date.today + 30).iso8601))
    Shotgun::Signing.load(home: home)
  end
end
