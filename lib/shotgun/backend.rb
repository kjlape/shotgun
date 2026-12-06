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

  # Parses --allow-backends values like Profile.allowed parses
  # --allow-profiles: each a comma-separated list of backend names, several
  # flags intersect (a wrapper adding its own restriction can never undo the
  # caller's). An unknown name is a usage error, as for --allow-profiles.
  # @param values [Array<String>] one entry per --allow-backends flag
  # @return [Array<String>, nil] the allowed backends in registry order; nil
  #   when no flag was given (no restriction)
  # @raise [Shotgun::Error] on an unknown or empty name, or when the
  #   intersection is empty
  def self.allowed(values)
    return nil if values.nil? || values.empty?

    known = registry.keys
    sets = values.map do |value|
      names = value.to_s.split(",", -1).map(&:strip)
      if names.empty? || names.any?(&:empty?)
        raise Shotgun::Error, "--allow-backends needs a comma-separated list of: #{known.join(", ")}"
      end
      unknown = names - known
      unless unknown.empty?
        raise Shotgun::Error, "--allow-backends: unknown backend #{unknown.first.inspect} " \
                              "(expected one of: #{known.join(", ")})"
      end
      names
    end
    allowed = known.select { |name| sets.all? { |set| set.include?(name) } }
    raise Shotgun::Error, "--allow-backends: the flags given allow no backend at all" if allowed.empty?

    allowed
  end

  # Refuses a backend outside a supervisor's --allow-backends set, before
  # any prompt (D16), so unattended work can insist on a backend.
  # @param backend [Module] the chosen backend
  # @param allowed [Array<String>, nil] from allowed; nil: anything goes
  # @return [nil]
  # @raise [Shotgun::Refused] refusal "backend_not_allowed" with backend and
  #   allowed_backends
  def self.restrict!(backend, allowed)
    return nil if allowed.nil? || allowed.include?(backend::NAME)

    raise Shotgun::Refused.new("backend #{backend::NAME} is not allowed by --allow-backends #{allowed.join(",")}; " \
                               "not launching",
                               refusal: "backend_not_allowed",
                               details: {"backend" => backend::NAME, "allowed_backends" => allowed})
  end
end

require_relative "backend/podman"
require_relative "backend/guarantees"
