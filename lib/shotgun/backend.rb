require_relative "error"

# The sandbox backends this Shotgun can launch into, and the guarantees each
# one keeps. A backend is one module per engine (Backend::Podman), reached
# only through this registry: the host picks it (--backend, never
# .pi-sandbox), sessions remember it, and stop/deliver/clean go back through
# the one that started them.
#
# Functional core: only available! and for_session! shell out, through the
# backend's own availability.
module Shotgun::Backend
  # what --backend means when it isn't passed, and what a record without a
  # "backend" object was started on (D8)
  DEFAULT = "podman"

  # Every guarantee a backend can keep (D3), in the order refusals, `shotgun
  # backends` and the docs list them. Keys are the stable machine tokens on
  # exit events; values are the phrases `shotgun backends` prints.
  GUARANTEES = {
    repo_only_writes: "repo-only writes",
    ro_host_repo: "read-only host repo (git mode)",
    secret_masking: "secret masking",
    egress_allowlist: "egress allowlist",
    resource_limits: "resource limits",
    uid_remap: "uid remap",
    image_contract: "image contract",
    nested_engine: "nested engine (compose)",
    gui_socket: "gui socket",
    no_host_env: "no host env",
    isolation: "process/network/keyring isolation",
    signing_key_delivery: "signing key delivery"
  }.freeze

  # ok: the backend can run here; reason: why not (nil when ok); version:
  # major.minor of the engine (nil when not ok)
  Availability = Struct.new(:ok, :reason, :version, keyword_init: true)

  # The chosen or recorded backend can't run on this host. Not a Refused:
  # nothing is wrong with the request, the host lacks the engine, so a launch
  # exits 3 like any launch failure.
  class Unavailable < Shotgun::Error; end

  # @return [Hash{String => Module}] backend name => backend; podman is the
  #   only one this cycle (D15, D21)
  def self.registry
    {Podman::NAME => Podman}
  end

  # @return [Array<Module>] every registered backend
  def self.all
    registry.values
  end

  # The backend --backend names. Checks the name only, never the host.
  # @param name [String]
  # @return [Module] the backend
  # @raise [Shotgun::Error] for a name no backend has (D15)
  def self.fetch!(name)
    registry.fetch(name) do
      raise Shotgun::Error, %(unknown backend "#{name}" (available: #{registry.keys.join(", ")}))
    end
  end

  # Checked before planning, so a host without the engine fails before any
  # prompt, build or record (D17).
  # @param backend [Module]
  # @return [Module] the backend
  # @raise [Unavailable] when it can't run here
  def self.available!(backend)
    availability = backend.availability
    return backend if availability.ok

    raise Unavailable, "backend #{backend::NAME} is not available: #{availability.reason}"
  end

  # The backend a session was started on. Records from before backends
  # existed have no "backend" object and ran on podman (D8); they are never
  # rewritten.
  # @param record [Hash] a session record
  # @return [String]
  def self.name_of(record)
    record.dig("backend", "name") || DEFAULT
  end

  # The backend that must stop, deliver or clean a session: the one that
  # started it, and only if it can run here (D9).
  # @param record [Hash] a session record
  # @return [Module] the backend
  # @raise [Unavailable] when the recorded backend is unknown to this
  #   Shotgun or can't run on this host
  def self.for_session!(record)
    name = name_of(record)
    backend = registry[name]
    reason = if backend.nil? then "this shotgun has no backend named #{name}"
             else (availability = backend.availability).ok ? nil : availability.reason
             end
    return backend unless reason

    raise Unavailable, "session #{record["id"]} was started on backend #{name}, which is not available: #{reason}"
  end
end

require_relative "backend/podman"
