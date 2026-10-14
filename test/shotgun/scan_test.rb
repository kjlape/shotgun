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

  def test_lone_container_build_file_is_not_compose
    %w[Containerfile Dockerfile Dockerfile.dev app.Containerfile].each do |name|
      in_tmp_repo do |dir|
        FileUtils.touch File.join(dir, name)
        assert_equal false, Shotgun::Scan.repo_facts(dir).has_compose_file, name
      end
    end
  end

  def test_dockerfile_with_compose_file_is_compose
    in_tmp_repo do |dir|
      FileUtils.touch File.join(dir, "Dockerfile")
      FileUtils.touch File.join(dir, "compose.yml")
      assert_equal true, Shotgun::Scan.repo_facts(dir).has_compose_file
    end
  end

  def test_detects_gui_crate_in_cargo_toml
    {
      "bare key" => %([dependencies]\ngtk = "0.18"\n),
      "workspace dep" => %([dependencies]\ngtk.workspace = true\n),
      "dependency table" => %([dependencies.iced]\nversion = "0.12"\n),
      "target-specific" => %([target.'cfg(unix)'.dependencies]\neframe = "0.27"\n),
      "target-specific table" => %([target.'cfg(unix)'.dependencies.slint]\nversion = "1"\n),
      "workspace root" => %([workspace]\nmembers = ["app"]\n\n[workspace.dependencies]\nrelm4 = "0.8"\n),
      "renamed" => %([dependencies]\nui = { package = "gtk4", version = "0.8" }\n)
    }.each do |label, toml|
      in_tmp_repo do |dir|
        File.write File.join(dir, "Cargo.toml"), toml
        assert_equal true, Shotgun::Scan.repo_facts(dir).has_gui_markers, label
      end
    end
  end

  def test_non_gui_cargo_toml_has_no_gui_markers
    in_tmp_repo do |dir|
      File.write File.join(dir, "Cargo.toml"), %([package]\nname = "gtk-cli-helper"\ndescription = "not gtk"\n\n[dependencies]\nclap = "4"\n)
      assert_equal false, Shotgun::Scan.repo_facts(dir).has_gui_markers
    end
  end

  def test_malformed_cargo_toml_has_no_gui_markers
    in_tmp_repo do |dir|
      File.write File.join(dir, "Cargo.toml"), %([dependencies\ngtk = \n)
      assert_equal false, Shotgun::Scan.repo_facts(dir).has_gui_markers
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

  def test_names_the_files_behind_each_flag
    in_tmp_repo do |dir|
      FileUtils.touch File.join(dir, "compose.yml")
      FileUtils.touch File.join(dir, "Dockerfile")
      FileUtils.mkdir File.join(dir, "data")
      FileUtils.touch File.join(dir, "data", "app.desktop")
      File.write File.join(dir, "Cargo.toml"), %([dependencies]\ngtk4 = "0.9"\n)
      FileUtils.mkdir_p File.join(dir, "build-aux", "flatpak")
      File.write File.join(dir, "build-aux", "flatpak", "org.example.App.json"), %({\n  "app-id": "org.example.App"\n})
      facts = Shotgun::Scan.repo_facts(dir)
      assert_equal ["compose.yml"], facts.compose_markers
      assert_equal ["data/app.desktop", "Cargo.toml", "build-aux/flatpak/org.example.App.json"], facts.gui_markers
    end
    in_tmp_repo do |dir|
      facts = Shotgun::Scan.repo_facts(dir)
      assert_equal [[], []], [facts.compose_markers, facts.gui_markers]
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
