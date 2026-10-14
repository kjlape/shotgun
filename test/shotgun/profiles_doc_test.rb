require_relative "../test_helper"

class ProfilesDocTest < Minitest::Test
  def test_gui_section_states_weaker_by_design
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/cannot see other repos — not: cannot\s*\n?pester the compositor|weaker by design/, doc)
    assert_match(/hole \(input,\s*clipboard, surfaces\)/m, doc)
  end

  def test_each_profile_documented
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    %w[repo compose gui gui-compose].each do |p|
      assert_match(/^## `#{Regexp.escape(p)}`$/, doc)
    end
  end

  # The sandbox-image section must name both keys, their mutual exclusion,
  # and the limits of the text-only contract check — the docs may not imply
  # a built-image verification the cycle does not do.
  def test_sandbox_image_section_documents_keys_exclusion_and_text_only_limits
    doc = File.read(File.expand_path("../../docs/profiles.md", __dir__))
    assert_match(/^## Sandbox image$/, doc)
    assert_match(/exactly one.{0,3} of two keys/, doc)
    assert_match(/setting both is a configuration error/, doc)
    assert_match(/pulled before launch/, doc)
    assert_match(/exact bytes/, doc)
    assert_match(/no caching\s*policy/, doc)
    assert_match(/text-only preflight/, doc)
    assert_match(/does \*\*not\*\* verify/, doc)
    assert_match(/the\s+uid\/gid `dev` actually maps to/, doc)
    assert_match(/no post-build image inspection at runtime/, doc)
    assert_match(/not.*covered.*without any re-prompt|are \*\*not\*\* covered/, doc)
    assert_match(/no image publishing or pushing, no digest pinning/, doc)
  end
end
