require_relative "../integration_helper"
require_relative "../signing_helper"
require "open3"
require "fileutils"
require "tmpdir"

# The setup script's signing half, run in a real container: a commit made
# through it is SSH-signed with the agent identity, and an image without
# ssh-keygen stops the session before cloning. The bind mount of the test key
# is test-only, not product code.
class Shotgun::SigningCloneIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  IMAGE = "localhost/shotgun-agent:latest".freeze
  KEY_PATH = "/run/secrets/shotgun-signing-test".freeze
  BASE = "main".freeze

  def test_a_commit_through_the_setup_script_is_signed_by_the_agent
    skip "ssh-keygen not installed" unless SigningHelper.ssh_keygen?
    Dir.mktmpdir do |dir|
      home = File.join(dir, "home")
      FileUtils.mkdir_p(home)
      key = SigningHelper.with_signing_key(home, name: "Agent Smith", email: "agent@example.test")
      repo = init_repo(File.join(dir, "repo"))
      sha = capture("git", "-C", repo, "rev-parse", "HEAD").strip

      script = Shotgun::Session.setup_command(
        id: "test", base: sha, name: key.name, email: key.email, signing: {key_path: KEY_PATH},
        command: ["sh", "-c", "git commit --allow-empty -q -m signed && git cat-file -p HEAD"]
      )
      out, err, status = Open3.capture3(
        "podman", "run", "--rm", "--user", "root", "--entrypoint", "",
        "-v", "#{repo}:/host:ro",
        "-v", "#{Shotgun::Signing.private_key_path(home)}:#{KEY_PATH}:ro",
        IMAGE, *script
      )
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^gpgsig -----BEGIN SSH SIGNATURE-----$/, out)
      assert_match(/^author Agent Smith <agent@example\.test> /, out)
      assert_match(/^committer Agent Smith <agent@example\.test> /, out)
    end
  end

  def test_an_image_without_ssh_keygen_stops_before_cloning
    script = Shotgun::Session.setup_command(
      id: "test", base: "0" * 40, name: "A", email: "a@example.test", signing: {key_path: KEY_PATH},
      command: ["true"]
    )
    out, err, status = Open3.capture3("podman", "run", "--rm", "docker.io/library/alpine:3.24", *script)
    assert_equal 127, status.exitstatus, out + err
    assert_includes err, "shotgun: signing = true needs ssh-keygen in the image"
    refute_includes err, "clone"
  end

  private

  def init_repo(path)
    FileUtils.mkdir_p(path)
    system("git", "init", "-q", "-b", BASE, path, exception: true)
    system("git", "-C", path, "-c", "user.name=h", "-c", "user.email=h@example.test",
           "commit", "--allow-empty", "-q", "-m", "init", exception: true)
    path
  end

  def capture(*cmd)
    IO.popen(cmd, &:read)
  end
end
