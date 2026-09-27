require_relative "../test_helper"
require "fileutils"
require "tmpdir"

class Shotgun::ScanTest < Minitest::Test
  def test_detects_docker_compose_yml
    in_tmp_repo do |dir|
      FileUtils.touch File.join(dir, "docker-compose.yml")
      assert_equal true, Shotgun::Scan.repo_facts(dir).has_compose_file
    end
  end

  def test_detects_compose_yaml
    in_tmp_repo do |dir|
      FileUtils.touch File.join(dir, "compose.yaml")
      assert_equal true, Shotgun::Scan.repo_facts(dir).has_compose_file
    end
  end

  def test_detects_root_desktop_entry
    in_tmp_repo do |dir|
      FileUtils.touch File.join(dir, "app.desktop")
      assert_equal true, Shotgun::Scan.repo_facts(dir).has_gui_markers
    end
  end

  def test_detects_desktop_entry_in_data_dir
    in_tmp_repo do |dir|
      FileUtils.mkdir File.join(dir, "data")
      FileUtils.touch File.join(dir, "data", "app.desktop")
      assert_equal true, Shotgun::Scan.repo_facts(dir).has_gui_markers
    end
  end

  def test_detects_gui_framework_in_package_json
    in_tmp_repo do |dir|
      File.write File.join(dir, "package.json"), '{"dependencies":{"electron":"^1.0"}}'
      assert_equal true, Shotgun::Scan.repo_facts(dir).has_gui_markers
    end
  end

  def test_plain_repo_has_no_markers
    in_tmp_repo do |dir|
      FileUtils.touch File.join(dir, "Gemfile")
      facts = Shotgun::Scan.repo_facts(dir)
      assert_equal false, facts.has_compose_file
      assert_equal false, facts.has_gui_markers
    end
  end

  def test_raises_for_nonexistent_directory
    assert_raises(Shotgun::Error) { Shotgun::Scan.repo_facts("/nonexistent/nope") }
  end

  private

  def in_tmp_repo
    Dir.mktmpdir do |dir|
      FileUtils.touch File.join(dir, "README.md")
      yield dir
    end
  end
end
