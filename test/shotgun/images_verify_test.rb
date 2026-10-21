require_relative "../test_helper"
require_relative "images_test_helper"

class Shotgun::ImagesVerifyTest < Minitest::Test
  include Shotgun::ImagesTestHelper

  def test_verify_names_a_wrong_image_user
    assert_verify_error(/built image must run as user 'dev' with uid\/gid 65535 \(found: user app\)/,
                        config: {"User" => "app"})
    assert_verify_error(/built image must run as user 'dev' .*\(found: no user \(root\)\)/, config: {"User" => ""})
    assert verifies(config: {"User" => "65535:65535"})
  end

  def test_verify_names_a_wrong_working_directory
    assert_verify_error(/built image must have working directory \/workspace \(found: \/srv\)/,
                        config: {"WorkingDir" => "/srv"})
  end

  # Exactly [ENTRYPOINT]: a shell-form ENTRYPOINT passes the text preflight
  # but builds as /bin/sh -c …, which swallows the launch command.
  def test_verify_names_a_wrong_entrypoint
    ep = Shotgun::Images::ENTRYPOINT
    assert_verify_error(/built image must have entrypoint \["#{Regexp.escape(ep)}"\] in exec form \(found: \["\/bin\/sh","-c","#{Regexp.escape(ep)}"\]\)/,
                        config: {"Entrypoint" => ["/bin/sh", "-c", ep]})
    assert_verify_error(/in exec form \(found: \["#{Regexp.escape(ep)}","extra"\]\)/, config: {"Entrypoint" => [ep, "extra"]})
    assert_verify_error(/in exec form \(found: none\)/, config: {"Entrypoint" => nil})
  end

  # Declarations can pass while the user database disagrees: the probe's
  # answers are what count.
  def test_verify_names_a_wrong_uid_or_gid
    assert_verify_error(/built image's user must have uid\/gid 65535 \(found: uid 1000, gid 1000\)/,
                        probe: "1000\n1000\ndev\nexecutable\n")
    assert_verify_error(/\(found: uid 65535, gid 0\)/, probe: "65535\n0\ndev\nexecutable\n")
  end

  def test_verify_names_a_wrong_user_database_entry
    assert_verify_error(/built image's uid 65535 must be named 'dev' in its user database \(found: app\)/,
                        probe: "65535\n65535\napp\nexecutable\n")
    assert_verify_error(/\(found: no entry\)/, probe: "65535\n65535\n\nexecutable\n")
  end

  def test_verify_names_a_missing_or_non_executable_entrypoint
    assert_verify_error(/built image's entrypoint #{Regexp.escape(Shotgun::Images::ENTRYPOINT)} is missing or not executable by 'dev'/,
                        probe: "65535\n65535\ndev\nmissing\n")
  end

  # No shell or no id in the image: nothing could be checked, so refuse.
  def test_verify_fails_closed_when_the_probe_cannot_run
    assert_verify_error(/could not verify the built image's user and entrypoint .*executable file `\/bin\/sh` not found/,
                        probe_status: 127, probe: "", probe_err: "crun: executable file `/bin/sh` not found")
    assert_verify_error(/could not verify/, probe: "\n\ndev\nexecutable\n")
    assert_verify_error(/could not verify .*exit 1/, probe_status: 1, probe: "")
  end

  def test_verify_fails_closed_when_the_image_cannot_be_inspected
    runner = ->(argv) { argv[1] == "image" ? result(125, err: "no such image") : result }
    error = assert_raises(Shotgun::Error) { Shotgun::Images.verify(IMAGE_ID, path: "sandbox/Containerfile", runner: runner) }
    assert_match(/could not inspect the built image #{IMAGE_ID}: no such image/, error.message)
    runner = ->(_argv) { result(out: "[]") }
    error = assert_raises(Shotgun::Error) { Shotgun::Images.verify(IMAGE_ID, path: "sandbox/Containerfile", runner: runner) }
    assert_match(/could not read the built image's metadata/, error.message)
  end

  private

  # @return [Boolean] true when verify accepts the faked image
  def verifies(**fake)
    Shotgun::Images.verify(IMAGE_ID, path: "sandbox/Containerfile", runner: fake_podman(**fake))
    true
  end

  def assert_verify_error(expectation, **fake)
    error = assert_raises(Shotgun::Error) do
      Shotgun::Images.verify(IMAGE_ID, path: "sandbox/Containerfile", runner: fake_podman(**fake))
    end
    assert_match(/\Asandbox\/Containerfile: /, error.message)
    assert_match(expectation, error.message)
  end
end
