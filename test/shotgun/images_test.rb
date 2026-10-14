require_relative "../test_helper"

class Shotgun::ImagesTest < Minitest::Test
  IMAGE = "quay.io/me/rust-dev:latest"
  MISSING = "localhost/foo:1"

  def test_nil_and_empty_image_are_noops_returning_nil
    calls = []
    runner = ->(argv) { calls << argv; [0, ""] }
    assert_nil Shotgun::Images.ensure_pulled(nil, runner: runner)
    assert_nil Shotgun::Images.ensure_pulled("", runner: runner)
    assert_empty calls
  end

  def test_existing_image_needs_no_pull
    calls = []
    runner = ->(argv) { calls << argv; [0, ""] }
    assert_equal IMAGE, Shotgun::Images.ensure_pulled(IMAGE, runner: runner)
    assert_equal [["podman", "image", "exists", IMAGE]], calls
  end

  def test_missing_image_is_pulled_exactly_once
    calls = []
    runner = ->(argv) { calls << argv; argv[1] == "image" ? [1, ""] : [0, ""] }
    assert_equal MISSING, Shotgun::Images.ensure_pulled(MISSING, runner: runner)
    assert_equal [
      ["podman", "image", "exists", MISSING],
      ["podman", "pull", MISSING]
    ], calls
  end

  def test_pull_failure_raises_descriptive_error
    runner = ->(_argv) { [1, "unauthorized: access to the requested resource is not authorized"] }
    error = assert_raises(Shotgun::Error) { Shotgun::Images.ensure_pulled(IMAGE, runner: runner) }
    assert_match(/failed to pull image #{Regexp.escape(IMAGE)}/, error.message)
    assert_match(/unauthorized/, error.message)
  end

  def test_default_shell_runner_uses_podman
    skip "podman not installed" unless system("podman", "--version", out: File::NULL, err: File::NULL)
    assert_equal Shotgun::Launch::DEFAULT_IMAGE, Shotgun::Images.ensure_pulled(Shotgun::Launch::DEFAULT_IMAGE)
  end
end
