require "open3"
require_relative "../error"
require_relative "../session"

# KeyTransport's podman backend: one podman secret per session, named
# shotgun-signing-<id>, mounted into the sandbox as a 0400 file owned by dev
# (uid/gid 65535, which keep-id maps the host user onto) under /run/secrets.
#
# Why a secret: podman copies it into the container's run dir (a tmpfs) at
# start, so nothing in the repo, /home/dev or the .pi volume ever holds it,
# and neither argv nor env carries it. The key bytes reach `podman secret
# create` on stdin only. While the secret exists, podman's file driver keeps
# a 0600 copy under ~/.local/share/containers (a Paths::PROTECTED_DIRS
# entry, never mounted), which is why teardown runs on every way a session
# can end and clean sweeps what a SIGKILL leaves.
#
# Secrets are found by name prefix, not by their shotgun.session label:
# podman 6.1.4 rejects `secret ls --filter label=`.
module Shotgun::KeyTransport::PodmanSecret
  PREFIX = "shotgun-signing-"
  LABEL = Shotgun::Session::LABEL
  DIR = "/run/secrets"
  UID = 65_535

  # @param id [String] session id  @return [String] the secret's name
  def self.name(id) = "#{PREFIX}#{id}"

  # @param id [String]  @return [String] where the key sits in the sandbox
  def self.key_path(id) = "#{DIR}/#{name(id)}"

  # The run flag that mounts the secret. Pure, so the plan can carry it, and
  # Session.swap_id renames it with the rest of the argv when an id is
  # redrawn.
  # @param id [String]  @return [Array<String>]
  def self.args(id)
    ["--secret", "#{name(id)},type=mount,target=#{key_path(id)},uid=#{UID},gid=#{UID},mode=0400"]
  end

  # Creates the session's secret, the key bytes on stdin. A same-named
  # secret is removed first: `secret create` has no portable --replace, and
  # the id is already claimed, so one can only be left by a SIGKILLed
  # launcher whose record is gone (clean found nothing to sweep).
  # @param id [String]  @param key_bytes [String] the private key
  # @param podman [#call] args, stdin → [output, success]
  # @raise [Shotgun::Error] when podman refuses
  def self.prepare(id, key_bytes, podman: method(:podman))
    Shotgun::Session.validate_id!(id)
    # its warnings are moot: a secret it could not remove fails the create
    teardown(id, podman: podman)
    out, ok = podman.call(["secret", "create", "--label", "#{LABEL}=#{id}", name(id), "-"], key_bytes)
    raise Shotgun::Error, "signing: podman secret create failed: #{out.to_s.strip}" unless ok
  end

  # Removes the session's secret; one that is already gone is fine.
  # @param id [String]  @param podman [#call]
  # @return [Array<String>] warning lines (empty when removed or absent)
  def self.teardown(id, podman: method(:podman))
    remove(name(id), podman: podman)
    []
  rescue Shotgun::Error => e
    ["shotgun: #{e.message}"]
  end

  # @param podman [#call]
  # @return [Hash{String => String}] session id → secret name, for every
  #   shotgun-signing-<id> secret; {} when podman can't be asked
  def self.list(podman: method(:podman))
    out, ok = podman.call(["secret", "ls", "--filter", "name=#{PREFIX}", "--format", "{{.Name}}"])
    return {} unless ok

    out.split.each_with_object({}) do |secret, found|
      next unless secret.start_with?(PREFIX)

      id = secret.delete_prefix(PREFIX)
      found[id] = secret if id.match?(Shotgun::Session::ID_RE)
    end
  end

  # @param handle [String] a secret name from list or name
  # @param podman [#call]
  # @raise [Shotgun::Error] when podman fails for any reason but "no such
  #   secret" (a concurrent clean or teardown got there first)
  def self.remove(handle, podman: method(:podman))
    unless handle.start_with?(PREFIX)
      raise Shotgun::Error, "refusing to remove secret #{handle}: not a signing key copy"
    end

    out, ok = podman.call(["secret", "rm", handle])
    return if ok || out.to_s.match?(/no such secret/i)

    raise Shotgun::Error, "podman secret rm #{handle} failed: #{out.to_s.strip}"
  end

  # Runs podman, stdin (when given) fed to it, stdout and stderr captured
  # apart; stderr joins the output only on failure.
  # @param args [Array<String>]  @param stdin [String, nil]
  # @return [Array(String, Boolean)]
  def self.podman(args, stdin = nil)
    out, err, status = Open3.capture3("podman", *args, stdin_data: stdin.to_s)
    [status.success? ? out : "#{out}#{err}", status.success?]
  rescue Errno::ENOENT
    ["podman is not installed", false]
  end
end
