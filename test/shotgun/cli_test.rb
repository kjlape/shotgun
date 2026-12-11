require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  class CliTest < Minitest::Test
    def test_detect_prints_compose_profile
      in_tmp_repo do |dir|
        FileUtils.touch File.join(dir, "docker-compose.yml")
        out, err, status = Open3.capture3(exe, "detect", dir)
        assert_equal 0, status.exitstatus, err
        assert_equal "compose\n", out
      end
    end

    def test_detect_prints_repo_profile
      in_tmp_repo do |dir|
        out, err, status = Open3.capture3(exe, "detect", dir)
        assert_equal 0, status.exitstatus, err
        assert_equal "repo\n", out
      end
    end

    # --help/-h/help exit 0 and name every subcommand — the scaffold syntax
    # from the sandbox-image-config cycle is the part the slice pins.
    def test_help_prints_usage_naming_scaffold_and_exits_zero
      ["--help", "-h", "help"].each do |flag|
        out, err, status = Open3.capture3(exe, flag)
        assert_equal 0, status.exitstatus, err
        assert_empty err
        assert_match(%r{shotgun scaffold \[--file <path>\]}, out)
      end
    end

    def test_skill_prints_a_skill_md_and_exits_zero
      out, err, status = Open3.capture3(exe, "skill")
      assert_equal 0, status.exitstatus, err
      assert_empty err
      assert_match(/\A---\nname: shotgun\ndescription: .+\n---\n/, out)
    end

    # The skill names only flags the CLI documents, so it can't drift from them.
    def test_skill_flags_all_appear_in_help
      skill, = Open3.capture3(exe, "skill")
      help, = Open3.capture3(exe, "--help")
      flags = skill.scan(/(?<![\w-])--[a-z][a-z-]+/).uniq - ["--help"]
      refute_empty flags
      flags.each { |flag| assert_includes help, flag, "skill names #{flag}, which --help doesn't" }
    end

    def test_skill_with_arguments_is_a_usage_error
      out, err, status = Open3.capture3(exe, "skill", "extra")
      assert_equal 2, status.exitstatus
      assert_empty out
      assert_match(/skill takes no arguments/, err)
    end

    def test_detect_missing_directory_exits_nonzero
      out, err, status = Open3.capture3(exe, "detect", "/nonexistent/nope")
      refute_equal 0, status.exitstatus
      assert_empty out
      refute_empty err
    end

    private

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end

    def in_tmp_repo
      Dir.mktmpdir do |dir|
        FileUtils.touch File.join(dir, "README.md")
        yield dir
      end
    end
  end
end
