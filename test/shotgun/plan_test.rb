require_relative "../test_helper"
require "fileutils"

class Shotgun::PlanTest < Minitest::Test
  FIXTURES = File.expand_path("../fixtures", __dir__)

  def test_profile_table
    {
      "plain-repo" => "repo",
      "compose-repo" => "compose",
      "gui-repo" => "gui",
      "gui-compose-repo" => "gui-compose",
      "pinned-repo" => "compose"
    }.each do |fixture, expected|
      plan = Shotgun::Plan.for(File.join(FIXTURES, fixture), [])
      assert_equal expected, plan.profile, fixture
    end
  end

  def test_repo_argv_shape
    plan = Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), ["echo", "hi"])
    assert_equal "podman", plan.argv.first
    assert_includes plan.argv, "/workspace"
    assert plan.argv.include?("echo")
  end

  def test_compose_argv_includes_nested_engine
    plan = Shotgun::Plan.for(File.join(FIXTURES, "compose-repo"), [])
    assert_includes plan.argv, "DOCKER_HOST=unix:/run/user/dev/podman/podman.sock"
    assert_includes plan.argv, "/dev/fuse"
  end

  def test_summary_order_and_consistency
    plan = Shotgun::Plan.for(File.join(FIXTURES, "plain-repo"), [])
    assert_equal [
      "detected profile: repo",
      "mounting: #{File.expand_path(File.join(FIXTURES, "plain-repo"))} → /workspace",
      "agent state: #{Shotgun::Slug.state_volume(File.expand_path(File.join(FIXTURES, "plain-repo")))}",
      "approvals: off",
      "launching agent…"
    ], plan.summary
    # consistency: values used in summary appear in argv
    assert_includes plan.argv.join(" "), Shotgun::Slug.state_volume(File.expand_path(File.join(FIXTURES, "plain-repo")))
    assert_includes plan.argv.join(" "), "/workspace"
  end

  def test_bad_override_propagates_with_key_named
    error = assert_raises(Shotgun::Error) do
      Shotgun::Plan.for(File.join(FIXTURES, "bad-override"), [])
    end
    assert_match(/memory/, error.message)
  end
end
