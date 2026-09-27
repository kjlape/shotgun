require_relative "../test_helper"

class Shotgun::SlugTest < Minitest::Test
  def test_deterministic
    a = Shotgun::Slug.state_volume("/home/kjlape/dev/clientrails")
    b = Shotgun::Slug.state_volume("/home/kjlape/dev/clientrails")
    assert_equal a, b
  end

  def test_differs_for_different_paths
    a = Shotgun::Slug.state_volume("/home/kjlape/dev/clientrails")
    b = Shotgun::Slug.state_volume("/home/kjlape/dev/other")
    refute_equal a, b
  end

  def test_format
    assert_match(/\Ashotgun-[a-z0-9]+-[0-9a-f]{6}\z/, Shotgun::Slug.state_volume("/home/kjlape/dev/ClientRails"))
  end
end
