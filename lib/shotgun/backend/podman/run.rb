# Podman backend, running a launch: sandbox_name, prepare_image,
# with_session_resources, run, classify, launch_failed_message.
# Slice 06 (run the launch through the backend) fills this file; until then
# it only reopens the module, so that slice owns it and no wave-2 slice edits
# backend/podman.rb.
module Shotgun::Backend::Podman
end
