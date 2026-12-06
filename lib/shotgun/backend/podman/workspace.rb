# Podman backend, the git-mode workspace and cleanup: workspace_handle,
# workspace_path, workspace_reader, workspace_exists?, remove_workspaces,
# network_exists?, orphan_networks, image_tags, execute_cleanup.
# Slice 04 (deliver and clean through the session's backend) fills this
# file; until then it only reopens the module, so that slice owns it and no
# wave-2 slice edits backend/podman.rb.
module Shotgun::Backend::Podman
end
