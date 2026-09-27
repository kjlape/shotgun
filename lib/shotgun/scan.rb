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

  # ScanRepo builds RepoFacts for dir.
  # @param dir [String]
  # @return [Shotgun::RepoFacts]
  # @raise [Shotgun::Error] if dir doesn't exist
  def self.repo_facts(dir)
    raise Shotgun::Error, "no such directory: #{dir}" unless File.directory?(dir)

    entries = Dir.entries(dir)

    has_compose = entries.any? { |e| COMPOSE_FILES.include?(e) }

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

    has_gui = desktop_entry || manifest_gui

    Shotgun::RepoFacts.new(
      has_compose_file: has_compose,
      has_gui_markers: has_gui,
      name: File.basename(File.expand_path(dir))
    )
  end
end
