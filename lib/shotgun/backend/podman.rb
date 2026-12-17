require "open3"
require_relative "../error"
require_relative "../key_transport"

# The rootless Podman backend: Shotgun's only one. A facade over the modules
# that already speak podman (Launch, Runner, Lifecycle, Deliver, Clean,
# Images, KeyTransport::PodmanSecret); their code and tests stay where they
# are. This file holds its identity, availability, guarantees, key transport
# and record; the companions required at the bottom hold the rest, one file
# per contract group, so no two slices edit this one.
#
# Never define self.name here: it would shadow Module#name. NAME is the
# backend's name.
module Shotgun::Backend::Podman
  NAME = "podman"
  # Shotgun only runs podman rootless (keep-id, the user's own store), so the
  # mode is a constant: asking `podman info` would add a podman call (D14).
  MODE = "rootless"

  # @return [String] what the launch summary prints after "backend: "
  def self.label
    "#{NAME} (#{MODE})"
  end

  # Whether podman runs here, from `podman --version` alone: Runner already
  # calls it before every launch, so no new podman subcommand is added (D14).
  # @param run [#call] argv → [output, Process::Status]; injected so tests
  #   needn't shell out
  # @return [Shotgun::Backend::Availability] version is major.minor
  #   ("podman version 6.1.4" → "6.1")
  def self.availability(run: ->(argv) { Open3.capture2e(*argv) })
    out, status = run.call(["podman", "--version"])
    unless status.success?
      return Shotgun::Backend::Availability.new(ok: false, reason: "podman --version failed: #{out.strip}")
    end

    Shotgun::Backend::Availability.new(ok: true, version: out[/(\d+\.\d+)/, 1])
  rescue Errno::ENOENT
    # Runner's wording for the same fact
    Shotgun::Backend::Availability.new(ok: false, reason: "podman is not installed")
  end

  # Podman keeps every guarantee (D3).
  # @return [Array<Symbol>] Backend::GUARANTEES keys, in their order
  def self.guarantees
    Shotgun::Backend::GUARANTEES.keys
  end

  # How a signing session's key reaches the sandbox (D2): a podman secret.
  # @return [Module] Shotgun::KeyTransport::PodmanSecret
  def self.key_transport
    Shotgun::KeyTransport::PodmanSecret
  end

  # The "backend" object records and the launch event carry (D7): the
  # backend's handles for the running sandbox and the git-mode workspace.
  # @param sandbox [String] the container name
  # @param workspace [String, nil] the git-mode session volume; nil outside
  #   git mode
  # @return [Hash{String => String, nil}]
  def self.record(sandbox:, workspace:)
    {"name" => NAME, "sandbox" => sandbox, "workspace" => workspace}
  end
end

require_relative "podman/processes"
require_relative "podman/workspace"
require_relative "podman/render"
require_relative "podman/run"
