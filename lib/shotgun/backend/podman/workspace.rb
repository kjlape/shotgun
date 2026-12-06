require_relative "../../deliver"
require_relative "../../clean"
require_relative "../../egress"
require_relative "../../signing"

# Podman backend, the git-mode workspace and cleanup (D11): deliver and clean
# reach a session's workspace, egress networks and image tags only through
# these. Podman's workspace is the named session volume holding the
# in-sandbox clone; the host reads it through its mountpoint under `podman
# unshare`, because the clone's files belong to the user namespace's subuids.
#
# Imperative shell: each method delegates to the module that already speaks
# podman (Deliver, Clean, Egress), so the podman commands stay byte for byte
# what they were (D14). Only the volume version of a workspace exists this
# cycle; a worktree one belongs to the bubblewrap pitch.
module Shotgun::Backend::Podman
  # The session's workspace: the backend object's handle (D7), or the
  # top-level "volume" of a record from before backends (D8).
  # @param record [Hash] a session record
  # @return [String, nil] the volume name; nil outside git mode
  def self.workspace_handle(record)
    return nil if record["git"] == false

    # only a "backend" object's string handle counts (like Session.reid's
    # guard); anything else falls back to the pre-backends volume
    backend = record["backend"]
    handle = backend["workspace"] if backend.is_a?(Hash)
    handle = record["volume"] unless handle.is_a?(String)
    handle.is_a?(String) ? handle : nil
  end

  # @param handle [String] the session volume
  # @return [String, nil] its host mountpoint; nil when the volume is gone
  # @raise [Shotgun::Error] when podman is missing or inspect fails otherwise
  def self.workspace_path(handle)
    Shotgun::Deliver.mountpoint(handle)
  end

  # The command prefix that can read the workspace from the host (for
  # Deliver's clone check, WorkspaceStatus and upload-pack): the clone is
  # owned by subuids, which only `podman unshare` maps back.
  # @return [Array<String>] Deliver::UNSHARE
  def self.workspace_reader
    Shotgun::Deliver::UNSHARE
  end

  # @param handle [String] the session volume
  # @return [Boolean] whether the volume still exists
  # @raise [Shotgun::Error] as workspace_path
  def self.workspace_exists?(handle)
    !workspace_path(handle).nil?
  end

  # Removes workspaces by exact name (Clean.remove: a volume already gone
  # counts as removed).
  # @param handles [Array<String>] session volumes
  # @yield [String] each removed handle
  # @return [Integer] how many are now gone
  # @raise [Shotgun::Error] when podman is missing or a removal fails
  def self.remove_workspaces(handles, &report)
    Shotgun::Clean.remove(handles, &report)
  end

  # @param name [String] an egress network
  # @param podman [#call] args → [output, ok]
  # @return [Boolean]
  def self.network_exists?(name, podman: Shotgun::Clean.method(:podman))
    podman.call(["network", "exists", name])[1]
  end

  # Egress networks a killed launch left (Egress.sweepable).
  # @param podman [#call] args → [output, ok]
  # @return [Array<String>] network names; [] when podman can't be asked
  def self.orphan_networks(podman: Shotgun::Clean.method(:podman))
    Shotgun::Egress.sweepable(podman: podman)
  end

  # Every tagged image, for clean's redundant-tag sweep. Untagged images
  # (<none>) are skipped: they have no tag to remove.
  # @param podman [#call] args → [output, ok]
  # @return [Array<Array(String, String)>] [tag, image id] pairs
  # @raise [Shotgun::Error] when `podman images` fails
  def self.image_tags(podman: Shotgun::Clean.method(:podman))
    out, ok = podman.call(["images", "--no-trunc", "--format", "{{.Repository}}:{{.Tag}} {{.ID}}"])
    raise Shotgun::Error, "podman images failed: #{out.strip}" unless ok

    out.lines.filter_map do |line|
      tag, id = line.split
      [tag, id] if tag && id && !tag.include?("<none>")
    end
  end

  # Whether podman is missing from this host, asked only after a podman call
  # has failed: deliver and clean find a missing engine on their first real
  # podman call, as they always did, and never add a probe to the commands
  # they run (D14). A PATH lookup, so it runs no podman.
  # @return [Boolean]
  def self.engine_missing?
    !Shotgun::Signing.runnable?("podman")
  end

  # Carries out a clean plan (Clean.execute). Every action is podman's this
  # cycle, signing key copies included (Clean removes those through this
  # backend's key_transport).
  # @param actions [Array<Shotgun::Clean::Action>]
  # @yield [Shotgun::Clean::Action, String, nil] each action and its error
  #   message (nil: done)
  # @return [Integer] how many failed
  def self.execute_cleanup(actions, &report)
    Shotgun::Clean.execute(actions, &report)
  end
end
