require_relative "../integration_helper"
require_relative "../signing_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"

# The whole signing path through the real CLI and podman: a git-mode launch
# with signing = true commits as the agent identity, signed by the agent key;
# `shotgun deliver` reports it so; host git verifies it against the store's
# public key; and no copy of the key is left in podman afterwards.
class Shotgun::SigningAcceptanceIntegrationTest < Minitest::Test
  include Shotgun::IntegrationTest

  def test_a_signing_launch_delivers_a_commit_signed_by_the_agent_key
    skip "ssh-keygen not installed" unless SigningHelper.ssh_keygen?
    Dir.mktmpdir do |tmp|
      tmp = File.realpath(tmp)
      home = File.join(tmp, "home")
      repo = sandbox_repo(File.join(tmp, "client"))
      FileUtils.mkdir_p(home)
      key = SigningHelper.with_signing_key(home, name: "Test agent", email: "agent@example.test")
      git = ["git", "-c", "user.name=h", "-c", "user.email=h@example.test", "-c", "commit.gpgsign=false"]
      system(*git, "init", "-q", "-b", "main", repo, exception: true)
      File.write(File.join(repo, ".pi-sandbox"), "git = true\nsigning = true\n")
      system(*git, "-C", repo, "add", ".pi-sandbox", exception: true)
      system(*git, "-C", repo, "commit", "-q", "-m", "init", exception: true)
      env = {"HOME" => home, **podman_engine_env}

      out, err, status = Open3.capture3(env, exe, "--yolo", repo, "--", "sh", "-c", "git commit -q --allow-empty -m signed")
      assert_equal 0, status.exitstatus, out + err
      assert_includes out, "signing: #{key.summary(Date.today)}"
      id = JSON.parse(File.read(Dir.glob(File.join(Shotgun::Session.dir(repo, home: home), "*.json")).first))["id"]
      branch = "shotgun/#{id}"
      secret = Shotgun::KeyTransport::PodmanSecret.name(id)
      left, = Open3.capture2("podman", "secret", "ls", "--filter", "name=#{secret}", "--format", "{{.Name}}")
      assert_empty left.strip, "the session's secret is removed when it ends"

      out, err, status = Open3.capture3(env, exe, "deliver", repo)
      assert_equal 0, status.exitstatus, out + err
      assert_match(/^    #{Regexp.escape(branch)}  1 commit, signed by agent key  "signed"$/, out)

      who, = Open3.capture2("git", "-C", repo, "log", "-1", "--format=%an <%ae>%n%cn <%ce>", branch)
      assert_equal "#{key.identity}\n#{key.identity}\n", who
      signers = File.join(tmp, "allowed_signers")
      File.write(signers, "#{key.email} #{File.read(Shotgun::Signing.private_key_path(home) + ".pub").split[0, 2].join(" ")}\n")
      out, err, status = Open3.capture3("git", "-C", repo, "-c", "gpg.ssh.allowedSignersFile=#{signers}",
                                        "verify-commit", branch)
      assert status.success?, out + err
      assert_includes err, "Good \"git\" signature for #{key.email}"
    end
  end
end
