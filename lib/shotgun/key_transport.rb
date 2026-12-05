require_relative "error"

# How the agent signing key reaches a session. One implementation per
# container backend; Plan, the CLI and Clean use only this interface, so a
# future backend implements its own method without touching them. A
# transport's copy is transient: Signing's store is the source of truth, and
# no copy may outlive the session (removed at session end, by `shotgun stop`
# when the launcher is gone, and by `shotgun clean`). The key never travels
# through argv, env, a host path the sandbox can see, /workspace, /home/dev
# or the .pi volume.
#
# Contract (module functions on the implementation; `podman:` is the
# backend's command runner, args (, stdin) → [output, success]):
#   key_path(id)                   -> String  in-container path of the private
#                                     key (pure: planning names it)
#   args(id)                       -> Array<String>  run flags that expose it at
#                                     key_path (pure: planning names them)
#   prepare(id, key_path, podman:) -> void  create the transient copy from the
#                                     host key file; raises Shotgun::Error
#   teardown(id, podman:)          -> Array<String>  remove it; idempotent and
#                                     best effort (never raises): warning
#                                     lines for anything it could not remove
#   list(podman:)                  -> Hash{id => handle}  every copy this
#                                     transport has (for clean); {} when the
#                                     backend can't be asked
#   remove(handle, podman:)        -> void  raises Shotgun::Error on failure
#                                     (clean reports it); already gone is fine
module Shotgun::KeyTransport
  # Creates the session's copy, runs the block, and removes the copy however
  # the block ends (normally, by an exception, or by a signal's exception).
  # Teardown problems are warned, never raised, so they can't mask the
  # block's own error.
  # @param transport [Module] an implementation of the contract above
  # @param id [String] the session id  @param key_path [String] the host
  #   private key (Signing.private_key_path)
  # @param podman [#call, nil] the transport's runner (nil: its default)
  # @return the block's value
  # @raise [Shotgun::Error] when prepare fails (nothing is left behind)
  def self.with_session(transport, id, key_path, podman: nil)
    runner = podman ? {podman: podman} : {}
    begin
      transport.prepare(id, key_path, **runner)
      yield
    ensure
      # also after a failed prepare: it may have left a copy half-way
      transport.teardown(id, **runner).each { |line| warn line }
    end
  end
end

require_relative "key_transport/podman_secret"

module Shotgun::KeyTransport
  # the only backend so far
  DEFAULT = PodmanSecret
end
