require_relative "../test_helper"
require "open3"
require "fileutils"
require "tmpdir"

module Shotgun
  # The egress allowlist as the CLI shows it: the --egress flag, the
  # pre-launch summary, the SHOTGUN_NO_LAUNCH argv, and the approval rule for
  # hosts .pi-sandbox adds under the flag.
  class CliEgressTest < Minitest::Test
    def test_dry_run_with_the_flag_shows_the_policy_and_the_network
      with_repo do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, "--headless", "--egress", repo, "true")
        assert_equal 0, status.exitstatus, err
        lines = out.lines(chomp: true)
        assert_includes lines, "egress: allowlist via proxy (--egress); direct connections and DNS are blocked, ports 443 and 80 only"
        assert_includes lines, "egress allow (built-in): #{Egress::DEFAULT_HOSTS.join(", ")}"
        assert_match(/ --network shotgun-egress-\h{8} --dns 127\.0\.0\.1 /, err)
        assert_match(%r{ -e HTTPS_PROXY\\=http://EGRESS_PROXY:3128 }, err)
        assert_match(/ -e NO_PROXY\\=localhost,127\.0\.0\.1,::1 /, err)
      end
    end

    def test_flag_order_is_free_and_run_takes_it_too
      with_repo do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, "run", "--egress", "--headless", repo, "--", "true")
        assert_equal 0, status.exitstatus, err
        assert_match(/^egress: allowlist via proxy \(--egress\)/, out)
      end
    end

    def test_without_the_flag_egress_is_open_and_said_so
      with_repo do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, repo, "true")
        assert_equal 0, status.exitstatus, err
        assert_match(/^egress: open \(unrestricted;/, out)
        refute_match(/--network/, err)
      end
    end

    # turning the policy on in .pi-sandbox narrows the sandbox: no prompt
    def test_pi_sandbox_policy_needs_no_approval
      with_repo(%([egress]\npolicy = "allowlist"\nallow = ["gems.mycorp.example"]\n)) do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, "--headless", repo, "true")
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true), "egress allow (.pi-sandbox): gems.mycorp.example"
        assert_match(/^egress: allowlist via proxy \(\.pi-sandbox\)/, out)
      end
    end

    # under the host-side flag, a host .pi-sandbox adds is a grant
    def test_hosts_added_under_the_flag_need_approval_headless_aborts
      with_repo(%([egress]\nallow = ["paste.example.com", "api.anthropic.com"]\n)) do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, "--headless", "--egress", repo, "true")
        assert_equal ApprovalRequired::EXIT_CODE, status.exitstatus, err
        assert_empty out
        assert_includes err, "egress allow beyond --egress: paste.example.com"
        refute_includes err, "beyond --egress: api.anthropic.com", "a built-in host is not wider"
      end
    end

    def test_the_flag_overrules_an_open_policy
      with_repo(%([egress]\npolicy = "open"\n)) do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, "--headless", "--egress", repo, "true")
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true), 'egress: .pi-sandbox policy = "open" ignored under --egress'
        assert_match(/--network shotgun-egress-/, err)
      end
    end

    def test_the_chosen_agents_hosts_are_listed
      with_repo do |repo, home|
        out, err, status = Open3.capture3(env(home), exe, "--headless", "--egress", "--agent", "claude", repo)
        assert_equal 0, status.exitstatus, err
        assert_includes out.lines(chomp: true), "egress allow (claude): api.anthropic.com, platform.claude.com"
      end
    end

    def test_bad_egress_table_is_a_usage_error
      with_repo(%([egress]\npolicy = "closed"\n)) do |repo, home|
        _, err, status = Open3.capture3(env(home), exe, repo, "true")
        assert_equal 2, status.exitstatus
        assert_match(/egress\.policy must be one of: open, allowlist/, err)
      end
    end

    def test_help_mentions_the_flag
      out, _, status = Open3.capture3(exe, "--help")
      assert_equal 0, status.exitstatus
      assert_match(/\[--egress\]/, out)
      assert_match(/--egress +deny network egress/, out)
    end

    private

    def with_repo(pi_sandbox = nil)
      Dir.mktmpdir do |tmp|
        tmp = File.realpath(tmp)
        repo = File.join(tmp, "repo")
        FileUtils.mkdir_p(repo)
        File.write(File.join(repo, ".pi-sandbox"), pi_sandbox) if pi_sandbox
        yield repo, File.join(tmp, "home")
      end
    end

    def env(home)
      {"SHOTGUN_NO_LAUNCH" => "1", "HOME" => home}
    end

    def exe
      File.expand_path("../../exe/shotgun", __dir__)
    end
  end
end
