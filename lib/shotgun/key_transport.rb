require_relative "error"
require_relative "paths"
require_relative "signing"

# How the agent signing key reaches a session. One implementation per
# sandbox backend, named by the backend itself (Backend::Podman.key_transport
# is PodmanSecret); Plan, the CLI and Clean reach it only through the
# session's backend and use only this interface, so a future backend
# implements its own method without touching them. A transport's copy is
# transient: Signing's store is the source of truth, and no copy may outlive
# the session (removed at session end, by `shotgun stop` when the launcher is
# gone, and by `shotgun clean`). The key never travels through argv, env, a
# host path the sandbox can see, /workspace, /home/dev or the .pi volume.
#
# with_session, not the backend, reads the store: it checks the key is still
# the one the plan committed to (D26) and hands the backend the bytes, so a
# backend never decides which key a session gets.
#
# Contract (module functions on the implementation; `podman:` is the
# backend's command runner, args (, stdin) → [output, success]):
#   key_path(id)                   -> String  in-container path of the private
#                                     key (pure: planning names it)
#   args(id)                       -> Array<String>  run flags that expose it at
#                                     key_path (pure: planning names them)
#   prepare(id, key_bytes, podman:) -> void  create the transient copy from
#                                     the private key's bytes, replacing any
#                                     same-named copy (the id is claimed, so
#                                     one can only be a dead session's
#                                     leftover); raises Shotgun::Error
#   teardown(id, podman:)          -> Array<String>  remove it; idempotent and
#                                     best effort (never raises): warning
#                                     lines for anything it could not remove
#   list(podman:)                  -> Hash{id => handle}  every copy this
#                                     transport has (for clean); {} when the
#                                     backend can't be asked
#   remove(handle, podman:)        -> void  raises Shotgun::Error on failure
#                                     (clean reports it); already gone is fine
module Shotgun::KeyTransport
  # Re-checks the planned key, creates the session's copy, runs the block,
  # and removes the copy however the block ends (normally, by an exception,
  # or by a signal's exception). Teardown problems are warned, never raised,
  # so they can't mask the block's own error.
  #
  # Why re-check: the plan read the key's metadata before an approval prompt
  # that can wait indefinitely; `signing remove` (and `create`) may run in
  # another terminal meanwhile. Handing over a different key would leave the
  # record naming one public key while the session signs with another.
  # @param transport [Module] an implementation of the contract above
  # @param id [String] the session id
  # @param key [Shotgun::Signing::Key] the key the plan committed to
  # @param repo [String] the repo (named by a refusal)
  # @param home [String] $HOME (Signing's store)
  # @param podman [#call, nil] the transport's runner (nil: its default)
  # @return the block's value
  # @raise [Shotgun::SigningRefused] signing_key_missing when the key is gone,
  #   signing_key_changed when the store holds a different key (nothing is
  #   created either way)
  # @raise [Shotgun::Error] when prepare fails (nothing is left behind)
  def self.with_session(transport, id, key, repo:, home: Shotgun::Paths.home, podman: nil)
    bytes = current_bytes!(key, repo: repo, home: home)
    runner = podman ? {podman: podman} : {}
    begin
      transport.prepare(id, bytes, **runner)
      yield
    ensure
      # also after a failed prepare: it may have left a copy half-way
      transport.teardown(id, **runner).each { |line| warn line }
    end
  end

  # @return [String] the private key's bytes, once the store still holds key
  # @raise [Shotgun::SigningRefused] when it doesn't
  def self.current_bytes!(key, repo:, home:)
    current = Shotgun::Signing.load(home: home)
    raise missing(repo) unless current
    raise changed(key, current, repo) unless current.fingerprint == key.fingerprint

    File.binread(Shotgun::Signing.private_key_path(home))
  rescue Errno::ENOENT
    raise missing(repo)
  rescue SystemCallError => e
    raise Shotgun::Error, "signing: can't read the agent key: #{e.message}"
  end
  private_class_method :current_bytes!

  def self.missing(repo)
    Shotgun::SigningRefused.new("the agent signing key was removed after this launch was planned; nothing ran " \
                                "(create one: shotgun signing create --name NAME --email EMAIL, then launch again)",
                                reason: "signing_key_missing", repo: repo)
  end
  private_class_method :missing

  def self.changed(planned, current, repo)
    Shotgun::SigningRefused.new("the agent signing key changed after this launch was planned " \
                                "(#{planned.short_fingerprint} then, #{current.short_fingerprint} now); " \
                                "nothing ran: launch again to use the current key",
                                reason: "signing_key_changed", repo: repo)
  end
  private_class_method :changed
end

require_relative "key_transport/podman_secret"
