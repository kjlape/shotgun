require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  # The CLI's dry run (SHOTGUN_NO_LAUNCH) must stay side-effect-free with a
  # containerfile key: it checks the contract (pure text) and derives the
  # tag, but never runs `podman build` — slice 03 moves the real build after
  # the approval.
  class CliContainerfileTest < Minitest::Test
    FIXTURE = File.expand_path("../fixtures/containerfile-repo", __dir__)

    def test_dry_run_prints_the_built_from_summary_and_argv_without_building
      out, err, status = Open3.capture3(no_launch_env, exe, "run", FIXTURE)
      assert_equal 0, status.exitstatus, err
      assert_match(/detected profile: repo\nimage: localhost\/shotgun-.+:repo \(built from sandbox\/Containerfile\)/, out)
      refute_match(/podman build/, err)
      assert_match(/would run: .*localhost\/shotgun-.+:repo$/, err)
    end

    def test_dry_run_reports_a_contract_break_instead_of_a_plan
      Dir.mktmpdir do |tmp|
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(File.join(repo, "sandbox"))
        File.write(File.join(repo, ".pi-sandbox"), "containerfile = \"sandbox/Containerfile\"\n")
        File.write(File.join(repo, "sandbox", "Containerfile"), "USER app\nWORKDIR /workspace\nENTRYPOINT [\"e\"]\n")

        out, err, status = Open3.capture3(no_launch_env, exe, "run", repo)
        assert_equal 2, status.exitstatus
        assert_empty out
        assert_match(/must run as user 'dev' with uid\/gid 65535 \(found: USER app\)/, err)
      end
    end

    private

    def no_launch_env
      {"SHOTGUN_NO_LAUNCH" => "1"}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
