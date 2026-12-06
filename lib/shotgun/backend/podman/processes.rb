# Podman backend, sessions' processes: running_session_ids, live_handles,
# signal, cleanup_after_lost_launcher. Imperative shell: each delegates to the
# podman code that already does it (Lifecycle, KeyTransport::PodmanSecret,
# Egress), so the commands and their tests stay as they are (D14).
module Shotgun::Backend::Podman
  # Ids of sessions whose container still carries the session label. A
  # session whose launcher was killed still counts as running while its
  # container lives, and as ended once it's gone (the container runs with
  # --rm), so the launcher never has to write an "ended" mark.
  # @return [Array<String>]
  # @raise [Shotgun::Error] "podman is not installed" (same as Runner), or when
  #   podman ps fails: guessing "nothing running" could deliver half a session
  def self.running_session_ids
    label = Shotgun::Session::LABEL
    # .Label, not `index .Labels`: podman 6 renders .Labels as a string, and
    # index on it fails the whole template.
    out = IO.popen(["podman", "ps", "--filter", "label=#{label}",
                    "--format", "{{.Label \"#{label}\"}}"], err: File::NULL, &:read)
    raise Shotgun::Error, "podman ps failed; can't tell which sessions are still running" unless $?.success?

    out.split("\n").map(&:strip).reject(&:empty?).uniq
  rescue Errno::ENOENT
    raise Shotgun::Error, "podman is not installed"
  end

  # Lifecycle.podman's output when the podman binary isn't there
  NOT_INSTALLED = "podman is not installed"

  # The session's containers, found by their label. Also how stop learns
  # podman is missing: no `podman --version` probe first, so the commands
  # stop runs stay what they were (D14).
  # @param id [String] the session  @param podman [#call] args → [out, ok]
  # @return [Array<String>] container ids
  # @raise [Shotgun::Backend::Unavailable] when podman isn't installed
  #   (message: the reason alone)
  # @raise [Shotgun::Error] when podman ps fails otherwise
  def self.live_handles(id, podman: Shotgun::Lifecycle.method(:podman))
    Shotgun::Lifecycle.containers(id, podman: podman)
  rescue Shotgun::Error => e
    raise Shotgun::Backend::Unavailable, NOT_INSTALLED if e.message.end_with?(": #{NOT_INSTALLED}")

    raise
  end

  # podman stop (SIGTERM, then SIGKILL after Runner::STOP_TIMEOUT) or podman
  # kill on the session's containers.
  # @param id [String]  @param handles [Array<String>] from live_handles
  # @param mode [String] "stop" or "kill"  @param podman [#call]
  # @return [void]
  # @raise [Shotgun::Error] when podman fails
  def self.signal(id, handles, mode, podman: Shotgun::Lifecycle.method(:podman))
    Shotgun::Lifecycle.signal(id, handles, mode, podman: podman)
  end

  # What a launcher's exit removes on podman, for when the launcher is gone:
  # the signing key's secret and the egress proxy and network (the container
  # ran with --rm). Idempotent: a session that had no key copy or no egress
  # just has nothing to remove. Never raises (teardown's and Egress.stop's
  # contract); problems come back as warning lines.
  # @param record [Hash] the session record
  # @return [Array<String>] warnings for the user
  def self.cleanup_after_lost_launcher(record)
    lines = key_transport.teardown(record["id"])
    network = record.dig("egress", "network")
    return lines unless network

    proxy = Shotgun::Egress::Proxy.new(network: network, container: network)
    lines + Shotgun::Egress.stop(proxy)
  end
end
