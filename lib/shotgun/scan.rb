require_relative "error"
require_relative "profile"
require "toml-rb"

class Shotgun::Scan
  COMPOSE_FILES = %w[compose.yml compose.yaml docker-compose.yml docker-compose.yaml].freeze
  GUI_MANIFESTS = %w[package.json Cargo.toml meson.build].freeze
  GUI_DEPS = {
    "package.json" => %w[electron gtk3 gtk4 qt libadwaita wx],
    "Cargo.toml" => %w[gtk gtk4 libadwaita slint iced egui eframe tauri druid relm4]
  }.freeze
  GUI_DIRS = %w[data desktop].freeze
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

    # only a compose file counts: a lone Dockerfile/Containerfile is usually a
    # deploy artifact (rails new ships one); pin profile = "compose" to opt in
    compose_markers = COMPOSE_FILES.select { |f| entries.include?(f) }

    desktop_entries = entries.select { |e| e.end_with?(".desktop") } +
      GUI_DIRS.flat_map do |d|
        sub = File.join(dir, d)
        next [] unless File.directory?(sub)

        Dir.children(sub).select { |e| e.end_with?(".desktop") }.sort.map { |e| File.join(d, e) }
      end

    gui_manifests = GUI_MANIFESTS.select do |m|
      path = File.join(dir, m)
      next false unless File.file?(path)
      next false unless GUI_DEPS.key?(m)

      if m == "Cargo.toml"
        cargo_deps(path).intersect?(GUI_DEPS[m])
      else
        content = File.read(path)
        GUI_DEPS[m].any? { |dep| content.match?(/["']#{Regexp.escape(dep)}["']/) }
      end
    end

    bundles = BUNDLE_FILES.select { |f| File.file?(File.join(dir, f)) } + flatpak_manifests(dir)

    gui_markers = desktop_entries.sort + gui_manifests + bundles

    Shotgun::RepoFacts.new(
      has_compose_file: compose_markers.any?,
      has_gui_markers: gui_markers.any?,
      name: File.basename(File.expand_path(dir)),
      compose_markers: compose_markers,
      gui_markers: gui_markers
    )
  end

  # crate names from [dependencies], [workspace.dependencies] and
  # [target.<cfg>.dependencies], including renamed deps (ui = { package = "gtk4" });
  # malformed TOML reads as no deps
  def self.cargo_deps(path)
    toml = TomlRB.load_file(path)
    tables = [toml["dependencies"], toml.dig("workspace", "dependencies")]
    tables += (toml["target"] || {}).values.map { |t| t["dependencies"] if t.is_a?(Hash) }
    tables.grep(Hash).flat_map do |deps|
      deps.map { |name, spec| (spec.is_a?(Hash) && spec["package"].is_a?(String)) ? spec["package"] : name }
    end
  rescue TomlRB::Error
    []
  end

  # @return [Array<String>] repo-relative paths of flatpak-builder manifests
  def self.flatpak_manifests(dir)
    FLATPAK_DIRS.flat_map do |sub|
      Dir.glob(File.join(dir, sub, "*.{json,yml,yaml}")).sort.select do |path|
        File.file?(path) && File.size(path) < 1_000_000 && File.foreach(path).first(20).any? { |l| l.match?(FLATPAK_APP_ID) }
      end.map { |path| sub == "." ? File.basename(path) : File.join(sub, File.basename(path)) }
    end
  end
end
