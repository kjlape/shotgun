require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  # Secret masking as the CLI shows it: the pre-launch summary and the
  # SHOTGUN_NO_LAUNCH argv.
  class CliMaskTest < Minitest::Test
    def test_dry_run_lists_masked_secrets_and_their_overlays
      Dir.mktmpdir do |tmp|
        tmp = File.realpath(tmp)
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(File.join(repo, "config", "credentials"))
        File.write(File.join(repo, ".env"), "KEY=1\n")
        File.write(File.join(repo, ".env.example"), "KEY=\n")
        File.write(File.join(repo, "config", "credentials", "production.key"), "k\n")
        home = File.join(tmp, "home")
        out, err, status = Open3.capture3(env(home), exe, "run", repo, "--", "true")
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true), "masked (empty, read-only): .env"
        assert_includes out.lines(chomp: true), "masked (empty, read-only): config/credentials/production.key"
        refute_match(/\.env\.example/, out)
        empty = File.join(home, ".cache", "shotgun", "empty")
        assert_match(%r{ -v #{Regexp.escape(empty)}:/workspace/\.env:ro,z }, err)
        assert_match(%r{ -v #{Regexp.escape(empty)}:/workspace/config/credentials/production\.key:ro,z }, err)
      end
    end

    def test_dry_run_names_a_symlink_out_of_the_repo
      Dir.mktmpdir do |tmp|
        tmp = File.realpath(tmp)
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(repo)
        File.write(File.join(tmp, "real.env"), "KEY=1\n")
        File.symlink(File.join(tmp, "real.env"), File.join(repo, ".env"))
        out, err, status = Open3.capture3(env(File.join(tmp, "home")), exe, "run", repo, "--", "true")
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true),
                        "not masked: .env (symlink out of the repo; its target is not mounted)"
        refute_match(/\.env:ro/, err)
      end
    end

    private

    def env(home)
      {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => home}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
