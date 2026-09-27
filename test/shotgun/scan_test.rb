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

  def test_detects_container_build_files_as_compose
    %w[Containerfile Dockerfile Dockerfile.dev app.Containerfile].each do |name|
      in_tmp_repo do |dir|
        FileUtils.touch File.join(dir, name)
        assert_equal true, Shotgun::Scan.repo_facts(dir).has_compose_file, name
      end
    end
  end

  def test_ignores_lookalike_names
    in_tmp_repo do |dir|
      FileUtils.touch File.join(dir, "Dockerfiles.md")
      FileUtils.touch File.join(dir, "notes-Containerfile")
      assert_equal false, Shotgun::Scan.repo_facts(dir).has_compose_file
    end
  end

  def test_detects_app_bundle_markers_as_gui
    %w[AppImageBuilder.yml electron-builder.json forge.config.js src-tauri/tauri.conf.json].each do |path|
      in_tmp_repo do |dir|
        FileUtils.mkdir_p File.dirname(File.join(dir, path))
        FileUtils.touch File.join(dir, path)
        assert_equal true, Shotgun::Scan.repo_facts(dir).has_gui_markers, path
      end
    end
  end

  def test_detects_flatpak_manifest_as_gui
    in_tmp_repo do |dir|
      FileUtils.mkdir_p File.join(dir, "build-aux", "flatpak")
      File.write File.join(dir, "build-aux", "flatpak", "org.example.App.json"), %({\n  "app-id": "org.example.App"\n})
      assert_equal true, Shotgun::Scan.repo_facts(dir).has_gui_markers
    end
    in_tmp_repo do |dir|
      File.write File.join(dir, "org.example.App.yml"), "app-id: org.example.App\n"
      assert_equal true, Shotgun::Scan.repo_facts(dir).has_gui_markers
    end
  end

  def test_plain_json_is_not_a_flatpak_manifest
    in_tmp_repo do |dir|
      File.write File.join(dir, "tsconfig.json"), %({"compilerOptions": {}})
      assert_equal false, Shotgun::Scan.repo_facts(dir).has_gui_markers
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
