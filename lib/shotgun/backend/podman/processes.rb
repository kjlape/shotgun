# Podman backend, sessions' processes: running_session_ids, live_handles,
# signal, cleanup_after_lost_launcher.
# Slice 03 (stop and list sessions by their backend) fills this file; until
# then it only reopens the module, so that slice owns it and no wave-2 slice
# edits backend/podman.rb.
module Shotgun::Backend::Podman
end
