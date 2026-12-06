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

    def test_limits_table_parses_and_is_nil_when_absent
      Dir.mktmpdir do |dir|
        assert_nil Override.load(dir).limits
        File.write(File.join(dir, ".pi-sandbox"), "[limits]\nmemory = \"2g\"\ncpus = 2\npids = 512\n")
        assert_equal({"memory" => 2 * 1024**3, "cpus" => 2.0, "pids" => 512}, Override.load(dir).limits)
      end
    end

    def test_limits_table_refuses_max_and_bad_values
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".pi-sandbox"), "[limits]\nmemory = \"max\"\n")
        assert_raises(Shotgun::Error) { Override.load(dir) }
        File.write(File.join(dir, ".pi-sandbox"), "[limits]\ncpus = \"lots\"\n")
        assert_raises(Shotgun::Error) { Override.load(dir) }
      end
    end

    def test_missing_file_is_noop
      in_tmp_repo do |dir|
        o = Override.load(dir)
        assert_nil o.profile
        assert_empty o.paths
        assert_nil o.image
        assert_nil o.containerfile
      end
    end

    def test_image_key_parses_and_containerfile_stays_nil
      in_tmp_repo(image: "quay.io/me/rust-dev:latest") do |dir|
        o = Override.load(dir)
        assert_equal "quay.io/me/rust-dev:latest", o.image
        assert_nil o.containerfile
      end
    end

    def test_containerfile_key_parses_and_image_stays_nil
      in_tmp_repo(containerfile: "sandbox/Containerfile") do |dir|
        o = Override.load(dir)
        assert_nil o.image
        assert_equal "sandbox/Containerfile", o.containerfile
      end
    end

    def test_image_and_containerfile_are_mutually_exclusive
      in_tmp_repo do |dir|
        File.write File.join(dir, ".pi-sandbox"),
          "image = \"quay.io/me/rust-dev:latest\"\ncontainerfile = \"sandbox/Containerfile\"\n"
        error = assert_raises(Error) { Override.load(dir) }
        assert_match(/image and containerfile are mutually exclusive/, error.message)
        assert_match(/image/, error.message)
        assert_match(/containerfile/, error.message)
      end
    end

    def test_empty_string_image_and_containerfile_are_treated_as_absent
      in_tmp_repo do |dir|
        File.write File.join(dir, ".pi-sandbox"), "image = \"\"\ncontainerfile = \"\"\n"
        o = Override.load(dir)
        assert_nil o.image
        assert_nil o.containerfile
      end
    end

    def test_non_string_image_and_containerfile_raise
      in_tmp_repo do |dir|
        ["image = 1", "image = true", 'containerfile = 1'].each do |bad|
          File.write File.join(dir, ".pi-sandbox"), bad
          error = assert_raises(Error, bad) { Override.load(dir) }
          assert_match(/must be a string/, error.message)
        end
      end
    end

    def test_mask_and_unmask_keys_parse_and_default_to_empty
      Dir.mktmpdir do |dir|
        assert_equal [[], []], Override.load(dir).then { |o| [o.mask, o.unmask] }
        File.write File.join(dir, ".pi-sandbox"), %(mask = ["secrets/", "*.jks"]\nunmask = [".env.test"]\n)
        o = Override.load(dir)
        assert_equal ["secrets/", "*.jks"], o.mask
        assert_equal [".env.test"], o.unmask
      end
    end

    def test_mask_and_unmask_refuse_bad_patterns
      Dir.mktmpdir do |dir|
        {%(mask = ".env") => /mask must be an array/, %(unmask = ["/etc/x"]) => /unmask: "\/etc\/x" must be repo-relative/,
         %(mask = ["../x"]) => /may not contain/}.each do |toml, message|
          File.write File.join(dir, ".pi-sandbox"), toml
          error = assert_raises(Shotgun::Error, toml) { Override.load(dir) }
          assert_match message, error.message
        end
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

    def test_git_true_parses
      in_tmp_repo do |dir|
        assert_equal false, Override.load(dir).git
        File.write File.join(dir, ".pi-sandbox"), "git = true\n"
        assert_equal true, Override.load(dir).git
        File.write File.join(dir, ".pi-sandbox"), "git = false\n"
        assert_equal false, Override.load(dir).git
        File.write File.join(dir, ".pi-sandbox"), %(paths = ["tmp/"]\n)
        assert_equal false, Override.load(dir).git
        ['git = "yes"', "git = 1"].each do |bad|
          File.write File.join(dir, ".pi-sandbox"), bad
          error = assert_raises(Error, bad) { Override.load(dir) }
          assert_match(/git must be true or false/, error.message)
        end
      end
    end

    def test_egress_table_parses
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".pi-sandbox"),
                   %([egress]\npolicy = "allowlist"\nallow = ["Gems.MyCorp.example"]\ndefaults = false\n))
        egress = Override.load(dir).egress
        assert_equal "allowlist", egress.policy
        assert_equal ["gems.mycorp.example"], egress.allow
        refute egress.defaults
      end
    end

    def test_egress_absent_is_nil
      in_tmp_repo(profile: "repo") { |dir| assert_nil Override.load(dir).egress }
    end

    def test_egress_bad_host_names_the_key
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, ".pi-sandbox"), %([egress]\nallow = ["github.com:22"]\n))
        error = assert_raises(Error) { Override.load(dir) }
        assert_match(/egress\.allow: "github\.com:22" has a port/, error.message)
      end
    end

    def test_agent_key_parses_and_refuses_unknown_names
      Dir.mktmpdir do |dir|
        assert_nil Override.load(dir).agent
        File.write(File.join(dir, ".pi-sandbox"), %(agent = "codex"\n))
        assert_equal "codex", Override.load(dir).agent
        File.write(File.join(dir, ".pi-sandbox"), %(agent = "aider"\n))
        error = assert_raises(Error) { Override.load(dir) }
        assert_match(/unknown agent "aider" \(expected one of: pi, claude, codex\)/, error.message)
        File.write(File.join(dir, ".pi-sandbox"), %(agent = 1\n))
        assert_match(/agent must be a string/, assert_raises(Error) { Override.load(dir) }.message)
      end
    end

    def test_git_requires_repo_profile
      pinned = Override::Override.new(profile: "compose", paths: [], git: true)
      error = assert_raises(Error) { Override.resolve("repo", pinned) }
      assert_match(/git = true needs the repo profile \(resolved: compose\)/, error.message)

      fixture = File.expand_path("../fixtures/override_git_compose", __dir__)
      detected = Profile.detect(Scan.repo_facts(fixture))
      assert_equal "compose", detected
      error = assert_raises(Error) { Override.resolve(detected, Override.load(fixture)) }
      assert_match(/resolved: compose/, error.message)

      granted = Override::Override.new(profile: nil, paths: ["tmp/"], git: true)
      assert_equal ["repo", ["tmp/"]], Override.resolve("repo", granted)
    end

    def test_signing_parses_as_a_boolean
      in_tmp_repo do |dir|
        assert_equal false, Override.load(dir).signing
        File.write File.join(dir, ".pi-sandbox"), "git = true\nsigning = true\n"
        assert_equal true, Override.load(dir).signing
        ['signing = "yes"', "signing = 1"].each do |bad|
          File.write File.join(dir, ".pi-sandbox"), "git = true\n#{bad}\n"
          assert_match(/signing must be true or false/, assert_raises(Error) { Override.load(dir) }.message)
        end
      end
    end

    def test_signing_needs_git
      error = assert_raises(Error) do
        Override.resolve("repo", Override::Override.new(profile: nil, paths: [], git: false, signing: true))
      end
      assert_equal ".pi-sandbox: signing = true needs git mode (git = true or --git)", error.message
      granted = Override::Override.new(profile: nil, paths: [], git: true, signing: true)
      assert_equal ["repo", []], Override.resolve("repo", granted)
    end

    # D29: --git is the other source of git mode for signing
    def test_signing_takes_git_mode_from_the_git_flag
      asks = Override::Override.new(profile: nil, paths: [], git: false, signing: true)
      assert_equal ["repo", []], Override.resolve("repo", asks, git_flag: true)
    end

    def test_git_refusal_carries_a_reason
      error = assert_raises(Refused) { Override.resolve("compose", Override::Override.new(git: true)) }
      assert_equal({"refusal" => "git_needs_repo_profile", "profile" => "compose"}, error.fields)
    end

    # --git asks for git mode from the host: same constraint, its own wording
    def test_git_flag_needs_the_repo_profile_too
      plain = Override::Override.new(profile: nil, paths: [], git: false)
      assert_equal ["repo", []], Override.resolve("repo", plain, git_flag: true)
      error = assert_raises(Refused) { Override.resolve("compose", plain, git_flag: true) }
      assert_equal "--git needs the repo profile (resolved: compose)", error.message
      assert_equal "git_needs_repo_profile", error.refusal
    end

    # --profile wins over a .pi-sandbox pin (Plan checks that it narrows)
    def test_profile_flag_wins_over_a_pin
      pinned = Override::Override.new(profile: "compose", paths: [], git: true)
      assert_equal ["repo", []], Override.resolve("compose", pinned, profile_flag: "repo")
      assert_equal ["repo", []], Override.resolve("compose", Override::Override.new(paths: []), profile_flag: "repo",
                                                                                              git_flag: true)
    end

    private

    def in_tmp_repo(profile: nil, paths: nil, image: nil, containerfile: nil)
      Dir.mktmpdir do |dir|
        if profile || paths || image || containerfile
          lines = []
          lines << "profile = #{profile.inspect}" if profile
          lines << "paths = #{paths.inspect}" if paths
          lines << "image = #{image.inspect}" if image
          lines << "containerfile = #{containerfile.inspect}" if containerfile
          File.write File.join(dir, ".pi-sandbox"), lines.join("\n")
        end
        yield dir
      end
    end
  end
end
