# Podman backend, rendering a Sandbox into podman argv: render,
# engine_summary_lines, state_summary_line, mounts_report.
# Slice 05 (render the sandbox from a backend-neutral description) fills
# this file; until then it only reopens the module, so that slice owns it and
# no wave-2 slice edits backend/podman.rb.
module Shotgun::Backend::Podman
end
