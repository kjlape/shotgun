require_relative "../integration_helper"
require_relative "../signing_helper"
require "securerandom"
require "set"

# The agent key through a real podman secret: inside the sandbox it is the
# key's file, 0400 and owned by dev at /run/secrets/shotgun-signing-<id>, and
# no secret is left once the session's wrapper returns or clean has run.
# Needs ssh-keygen on the host and the default agent image.
class Shotgun::KeyTransportIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  SECRET = Shotgun::KeyTransport::PodmanSecret

  def setup
    super
    skip "ssh-keygen not installed" unless SigningHelper.ssh_keygen?
    @tmp = Dir.mktmpdir
    @home = File.join(@tmp, "home")
    FileUtils.mkdir_p(@home)
    @planned = SigningHelper.with_signing_key(@home)
    @key = Shotgun::Signing.private_key_path(@home)
    @id = "kt-#{SecureRandom.hex(4)}"
  end

  def teardown
    # only this test's own secret
    system("podman", "secret", "rm", SECRET.name(@id), out: File::NULL, err: File::NULL) if @id
    FileUtils.rm_rf(@tmp) if @tmp
    super
  end

  def test_the_key_is_a_dev_owned_0400_file_and_gone_after_the_session
    out, err, status = Shotgun::KeyTransport.with_session(SECRET, @id, @planned, repo: @tmp, home: @home) do
      assert_includes secrets, SECRET.name(@id)
      Open3.capture3("podman", "run", "--rm", Shotgun::Launch::KEEP_ID, *SECRET.args(@id),
                     Shotgun::Launch::DEFAULT_IMAGE, "sh", "-c",
                     "head -n 1 #{SECRET.key_path(@id)}; ls -l #{SECRET.key_path(@id)}")
    end
    assert status.success?, err
    first, listing = out.lines.map(&:chomp)
    assert_equal File.readlines(@key, chomp: true).first, first
    assert_match(/\A-r-------- +\d+ +dev +dev /, listing)
    refute_includes secrets, SECRET.name(@id), "with_session removed it"
  end

  def test_clean_removes_a_copy_a_killed_launcher_left
    SECRET.prepare(@id, File.binread(@key))
    found = SECRET.list
    assert_equal SECRET.name(@id), found[@id]
    actions = Shotgun::Clean.orphan_secrets(found.slice(@id), Set.new)
    assert_equal 0, Shotgun::Clean.execute(actions)
    refute_includes secrets, SECRET.name(@id)
    assert_equal [], SECRET.teardown(@id), "a second removal is a no-op"
  end

  private

  def secrets
    IO.popen(["podman", "secret", "ls", "--format", "{{.Name}}"], &:read).split
  end
end
