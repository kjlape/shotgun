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
end
