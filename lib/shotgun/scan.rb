require_relative "error"
require_relative "profile"

class Shotgun::Scan
  COMPOSE_FILES = %w[compose.yml compose.yaml docker-compose.yml docker-compose.yaml].freeze
  GUI_MANIFESTS = %w[package.json Cargo.toml meson.build].freeze
  GUI_DEPS = {
    "package.json" => %w[electron gtk3 gtk4 qt libadwaita wx],
    "Cargo.toml" => %w[gtk slint iced egui tauri druid relm4]
  }.freeze
  GUI_DIRS = %w[data desktop].freeze
  # container build files suggest compose too: building/running the image
  # needs the nested engine (Containerfile, Dockerfile, Dockerfile.dev, app.Containerfile)
  CONTAINERFILE = /\A(?:(?:Container|Docker)file(?:\..+)?|.+\.(?:Container|Docker)file)\z/
  # app-bundle markers: packaging configs that only exist for desktop apps
  BUNDLE_FILES = %w[
    AppImageBuilder.yml AppImageBuilder.yaml
    electron-builder.yml electron-builder.yaml electron-builder.json electron-builder.json5
    electron-builder.toml forge.config.js forge.config.ts src-tauri/tauri.conf.json
  ].freeze
  # flatpak-builder manifests (e.g. org.example.App.json) name an app-id
  FLATPAK_DIRS = [".", "flatpak", "build-aux", "build-aux/flatpak"].freeze
  FLATPAK_APP_ID = /^\s*"?app-id"?\s*:/

  # ScanRepo builds RepoFacts for dir.
  # @param dir [String]
  # @return [Shotgun::RepoFacts]
  # @raise [Shotgun::Error] if dir doesn't exist
  def self.repo_facts(dir)
    raise Shotgun::Error, "no such directory: #{dir}" unless File.directory?(dir)

    entries = Dir.entries(dir)

    has_compose = entries.any? { |e| COMPOSE_FILES.include?(e) || e.match?(CONTAINERFILE) }

    desktop_entry = entries.any? { |e| e.end_with?(".desktop") } ||
      GUI_DIRS.any? do |d|
        sub = File.join(dir, d)
        File.directory?(sub) && Dir.children(sub).any? { |e| e.end_with?(".desktop") }
      end

    manifest_gui = GUI_MANIFESTS.any? do |m|
      path = File.join(dir, m)
      next false unless File.file?(path)
      next false unless GUI_DEPS.key?(m)

      content = File.read(path)
      GUI_DEPS[m].any? { |dep| content.match?(/["']#{Regexp.escape(dep)}["']/) }
    end

    bundle = BUNDLE_FILES.any? { |f| File.file?(File.join(dir, f)) } || flatpak_manifest?(dir)

    has_gui = desktop_entry || manifest_gui || bundle

    Shotgun::RepoFacts.new(
      has_compose_file: has_compose,
      has_gui_markers: has_gui,
      name: File.basename(File.expand_path(dir))
    )
  end

  def self.flatpak_manifest?(dir)
    FLATPAK_DIRS.any? do |sub|
      Dir.glob(File.join(dir, sub, "*.{json,yml,yaml}")).any? do |path|
        File.file?(path) && File.size(path) < 1_000_000 && File.foreach(path).first(20).any? { |l| l.match?(FLATPAK_APP_ID) }
      end
    end
  end
end
