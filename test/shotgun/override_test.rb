require_relative "../test_helper"
require "fileutils"
require "tmpdir"

module Shotgun
  class OverrideTest < Minitest::Test
    def test_parses_valid_override
      in_tmp_repo(profile: "compose", paths: ["~/.bundle", "tmp/"]) do |dir|
        o = Override.load(dir)
        assert_equal "compose", o.profile
        assert_equal ["~/.bundle", "tmp/"], o.paths
      end
    end

    def test_missing_file_is_noop
      in_tmp_repo do |dir|
        o = Override.load(dir)
        assert_nil o.profile
        assert_empty o.paths
      end
    end

    def test_unknown_key_raises_and_names_the_key
      in_tmp_repo do |dir|
        File.write File.join(dir, ".pi-sandbox"), 'memory = "4g"'
        error = assert_raises(Error) { Override.load(dir) }
        assert_match(/memory/, error.message)
      end
    end

    def test_unknown_profile_raises_and_names_the_key
      in_tmp_repo do |dir|
        File.write File.join(dir, ".pi-sandbox"), 'profile = "kubernetes"'
        error = assert_raises(Error) { Override.load(dir) }
        assert_match(/profile/, error.message)
      end
    end

    def test_malformed_toml_raises
      in_tmp_repo do |dir|
        File.write File.join(dir, ".pi-sandbox"), "profile ="
        assert_raises(Error) { Override.load(dir) }
      end
    end

    def test_duplicate_key_raises
      in_tmp_repo do |dir|
        File.write File.join(dir, ".pi-sandbox"), "profile = \"repo\"\nprofile = \"repo\"\n"
        error = assert_raises(Error) { Override.load(dir) }
        assert_match(/profile/, error.message)
      end
    end

    def test_resolve_override_wins
      detected = "repo"
      o = Override::Override.new(profile: "compose", paths: [])
      assert_equal ["compose", []], Override.resolve(detected, o)
    end

    def test_resolve_no_override_keeps_detection
      o = Override::Override.new(profile: nil, paths: [])
      assert_equal ["repo", []], Override.resolve("repo", o)
    end

    private

    def in_tmp_repo(profile: nil, paths: nil)
      Dir.mktmpdir do |dir|
        if profile || paths
          lines = []
          lines << "profile = #{profile.inspect}" if profile
          lines << "paths = #{paths.inspect}" if paths
          File.write File.join(dir, ".pi-sandbox"), lines.join("\n")
        end
        yield dir
      end
    end
  end
end
