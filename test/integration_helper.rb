require_relative "test_helper"
require "open3"
require "fileutils"
require "tmpdir"
require "json"

# Shared by the *_integration_test.rb files, which launch real podman
# sandboxes. Every launch leaves named volumes behind on purpose (the state
# volume, and in git mode a per-session volume), and a tmpdir repo is never
# launched again, so each test hands its repos to sandbox_repo and teardown
# removes their volumes. `volume rm -f` also removes any container still using
# one, so a test that fails mid-session doesn't leave a sandbox running.
module Shotgun::IntegrationTest
  def setup
    skip "set SHOTGUN_INTEGRATION=1 to run integration tests" unless ENV["SHOTGUN_INTEGRATION"]
    skip "podman not installed" unless system("podman", "--version", out: File::NULL, err: File::NULL)
    @sandbox_volumes = []
  end

  def teardown
    return if @sandbox_volumes.nil? || @sandbox_volumes.empty?

    names = IO.popen(["podman", "volume", "ls", "--format", "{{.Name}}"], &:read).split
    # session volumes are "<state volume>-<id>"; a state volume's slug has no
    # dashes, so this prefix can't match another repo's volumes
    doomed = names.select { |n| @sandbox_volumes.any? { |v| n == v || n.start_with?("#{v}-") } }
    return if doomed.empty?

    system("podman", "volume", "rm", "-f", *doomed, out: File::NULL, err: File::NULL)
  end

  # Registers a repo the test will launch, so teardown removes its volumes.
  # @param dir [String] the path exactly as passed to exe/shotgun
  # @return [String] dir
  def sandbox_repo(dir)
    @sandbox_volumes << Shotgun::Slug.state_volume(dir)
    dir
  end

  def exe
    File.expand_path("../exe/shotgun", __dir__)
  end

  # Rootless podman keeps its image/volume store under $XDG_DATA_HOME and its
  # storage/containers config under $XDG_CONFIG_HOME, each falling back to
  # $HOME. A test that hands the CLI a temporary HOME would otherwise move
  # podman onto a fresh store inside the tmpdir: the prebuilt default image
  # vanishes, and teardown (which runs under the real HOME) cleans the wrong
  # store. Pinning these to the test process's own values keeps setup,
  # launches and teardown on one store. Only the test's podman sees them.
  # @return [Hash{String=>String}] XDG_DATA_HOME and XDG_CONFIG_HOME
  def podman_engine_env
    home = ENV.fetch("HOME")
    xdg = ->(name, fallback) { ENV[name].to_s.empty? ? File.join(home, fallback) : ENV[name] }
    {"XDG_DATA_HOME" => xdg.call("XDG_DATA_HOME", ".local/share"),
     "XDG_CONFIG_HOME" => xdg.call("XDG_CONFIG_HOME", ".config")}
  end
end

# Safety net for a test that forgets sandbox_repo: name any shotgun volume the
# run created and didn't remove. It only warns, because a real launch outside
# the suite can create one at the same time.
if ENV["SHOTGUN_INTEGRATION"] && system("podman", "--version", out: File::NULL, err: File::NULL)
  volumes = -> { IO.popen(["podman", "volume", "ls", "--format", "{{.Name}}"], &:read).split }
  before = volumes.call
  Minitest.after_run do
    leaked = volumes.call.grep(/\Ashotgun-/) - before
    warn "integration tests left podman volumes behind: #{leaked.join(" ")}" unless leaked.empty?
  end
end
