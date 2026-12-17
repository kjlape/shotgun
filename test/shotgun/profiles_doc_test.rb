require_relative "../test_helper"

class ProfilesDocTest < Minitest::Test
  def test_gui_section_states_weaker_by_design
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/cannot see other repos — not: cannot\s*\n?pester the compositor|weaker by design/, doc)
    assert_match(/hole \(input,\s*clipboard, surfaces\)/m, doc)
  end

  def test_repo_section_documents_the_hooks_path_mount_and_its_tradeoff
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/`core\.hooksPath` that resolves/, doc)
    assert_match(/agent can't edit\s+in-repo hooks/, doc)
  end

  def test_each_profile_documented
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    %w[repo compose gui gui-compose].each do |p|
      assert_match(/^## `#{Regexp.escape(p)}`$/, doc)
    end
  end

  # The hardening flags, and that the nested-engine profiles go without.
  def test_privilege_hardening_is_stated_per_profile
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    section = ->(name) { doc[/^## #{Regexp.escape(name)}$.*?(?=^## )/m] }
    assert_match(/no capabilities.*--cap-drop=all.*no-new-privileges/m, section.("`repo`"))
    assert_match(/without `--cap-drop=all` and\s+`no-new-privileges`.*`newuidmap`/m, section.("`compose`"))
    assert_match(/`no-new-privileges`/, section.("`gui`"))
    assert_match(/without `--cap-drop=all` and\s+`no-new-privileges`/, section.("`gui-compose`"))
  end

  # The sandbox-image section must name both keys, their mutual exclusion,
  # both contract checks and the honest limits of the built-image one — the
  # docs may not imply more than the probe proves.
  def test_sandbox_image_section_documents_keys_exclusion_and_contract_checks
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/^## Sandbox image$/, doc)
    assert_match(/exactly one.{0,3} of two keys/, doc)
    assert_match(/setting both is a configuration error/, doc)
    assert_match(/pulled before launch/, doc)
    assert_match(/exact bytes/, doc)
    assert_match(/no caching\s*policy/, doc)
    assert_match(/\*\*Text preflight\*\*/, doc)
    assert_match(/Heredoc bodies/, doc)
    assert_match(/\*\*Built-image verification\*\*, after every build and before launch/, doc)
    assert_match(/immutable ID/, doc)
    assert_match(/no mounts, no network, every\s+capability dropped/, doc)
    assert_match(/strictly\s+less than any launch profile/, doc)
    assert_match(/runs that verified image ID, never the tag/, doc)
    assert_match(/trusts the image's own `sh` and `id`/, doc)
    assert_match(/only repo-built images are verified/, doc)
    assert_match(/not.*covered.*without any re-prompt|are \*\*not\*\* covered/, doc)
    assert_match(/no image publishing or pushing, no digest pinning/, doc)
  end

  # The host-side git check must say it is host-side, what it refuses, and
  # that the post-session half is a warning that needs shotgun to see the end.
  def test_repo_section_documents_the_host_side_git_check_and_its_limits
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/checks the\s+workspace's git metadata \*\*on the host\*\*/, doc)
    assert_match(/never runs\s+git on the repo/, doc)
    assert_match(/`commondir` file in a main checkout's `\.git`/, doc)
    assert_match(/the post-session warning is a warning, not a block/, doc)
    assert_match(/The scan prunes nothing/, doc)
  end

  # The masking section must say it covers every profile, that unmasking is
  # approval-gated, and the limits a reader would otherwise assume away.
  def test_secret_masking_section_states_scope_approval_and_limits
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/^## Secret files in the repo$/, doc)
    assert_match(/\*\*empty read-only\s+overlay\*\*/, doc)
    assert_match(/In \*\*every profile\*\*, and\s+in git mode too/, doc)
    assert_match(/headless launch never approves it/, doc)
    assert_match(/\*\*A secret file created during the session is not masked\*\*/, doc)
    assert_match(/renaming it over the old one/, doc)
    assert_match(/\*\*Only the working tree is masked\.\*\*/, doc)
  end

  # The egress section must say egress is open by default, what the policy
  # blocks (direct connections, DNS, nested containers), the approval rule
  # for --egress, and its limits.
  def test_network_egress_section_states_default_scope_and_limits
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/^## Network egress$/, doc)
    assert_match(/\*\*By default egress is unbounded:\*\*/, doc)
    assert_match(/\*\*off unless you turn it on\*\*/, doc)
    assert_match(/\*\*deny-by-default\*\*/, doc)
    assert_match(/The control is the network, not the\s+`HTTP_PROXY` variables/, doc)
    assert_match(/\*\*Nested containers in `compose` and `gui-compose` are covered too\*\*/, doc)
    assert_match(/never approved by a headless launch/, doc)
    assert_match(/\*\*An allowed host that accepts data is still a channel\*\*/, doc)
  end

  # The agents section must say what goes over (read-only, only the chosen
  # agent's), that the agent's home is session-only, that permission prompts
  # stay, and the token-refresh limit.
  def test_agents_section_states_forwarding_home_and_limits
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/^## Agents$/, doc)
    assert_match(/\*\*Only the chosen agent's files go over, read-only\.\*\*/, doc)
    assert_match(/\*\*discarded when it\s+ends\*\*/, doc)
    assert_match(/\*\*its permission prompts are untouched\*\*/, doc)
    assert_match(/\*\*A read-only token can't be refreshed and saved by the agent\.\*\*/, doc)
    assert_match(/\*\*The forwarded credential is readable by everything in the sandbox\.\*\*/, doc)
  end

  # The signing part must say what the key is, where it sits, that the
  # session can read it, that the allowlist doesn't stop it leaving, how a
  # headless refusal exits, and what a signature does and does not mean.
  def test_signed_agent_commits_section_states_the_key_guarantees
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    section = doc[/^#### Signed agent commits$.*?(?=^## )/m]
    refute_nil section, "a Signed agent commits part under repo with git = true"
    assert_includes section, "`/run/secrets/shotgun-signing-<session id>`"
    assert_match(/\*\*readable inside\*\*\s+the session/, section)
    assert_match(/no\s+host path, no host socket/, section)
    assert_match(/even\s+allowlisted hosts can carry the key out/, section)
    assert_includes section, "secretsdata.json"
    assert_match(/\*\*It does mean\*\* the commit was made by something holding the agent key: a\s+Shotgun session, unless the key has leaked\./, section)
    assert_match(/\*\*It does not mean\*\* a human reviewed the commit, or that the commit was\s+made inside the sandbox\./, section)
    assert_match(/\*\*The real controls\*\* are a distinct identity, a short expiry, and easy\s+removal\. A passphrase is not one of them/, section)

    headless = doc[/^### Headless launches$.*?(?=^### )/m]
    assert_match(/`signing = true` whose agent key is missing or expired is\s+refused \(exit 2\)/, headless)
    assert_match(/signing_key_missing.*signing_key_expired/, headless)
    assert_match(/It is never 75/, headless)
    assert_match(/exits 127/, doc[/^### The image contract$.*?(?=^## )/m][/Signing needs `ssh-keygen`.*?\n\n/m])
  end

  # The supervisor flags must say they only narrow, need no approval, and
  # where widening still goes.
  def test_headless_section_documents_the_narrowing_flags
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/`--profile` only narrows/, doc)
    assert_match(/refusal: "profile_widening"/, doc)
    assert_match(/flag needs no\s+approval, works with `--headless`/, doc)
    assert_match(/refusal:\s+"git_needs_repo_profile"/, doc)
    assert_match(/still needs an earlier yes\s+for that path/, doc)
  end

  # The per-backend guarantee table (D20): every guarantee a backend can keep
  # as a row, one column per backend (Podman alone for now), the refusal
  # rule, and that the repo can never choose the backend.
  def test_backends_section_names_every_guarantee_and_the_refusal_rule
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    section = doc[/^## Backends and their guarantees$.*/m]
    refute_nil section
    assert_match(/^\| Guarantee \| What it promises \| Required when \| Podman \|$/, section)
    Shotgun::Backend::GUARANTEES.each_value do |phrase|
      assert_match(/^\| #{Regexp.escape(phrase)} \|.*\| kept \|$/, section, phrase)
    end
    assert_equal Shotgun::Backend::GUARANTEES.size, section.scan(/^\| (?!Guarantee|---).*\| kept \|$/).size
    assert_match(/\*\*refused, never\s+downgraded\*\*/, section)
    assert_match(/refusal:\s+"backend_lacks_guarantee"/, section)
    assert_match(/`\.pi-sandbox` can never choose a\s+backend/, section)
    assert_match(/Podman's promise, not Shotgun's in general/, section)
    assert_match(/`backend` is not a `\.pi-sandbox` key/, doc)
    assert_match(/refusal:\s+"backend_not_allowed"/, doc)
  end
end
