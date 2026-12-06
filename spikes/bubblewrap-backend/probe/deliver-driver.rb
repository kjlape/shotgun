# Runs the REAL `shotgun deliver` CLI path (exe/shotgun → Deliver.prepare →
# check_clone → WorkspaceStatus → fetch → create_branches) with exactly the three
# podman touchpoints swapped for what a bwrap backend would supply:
#   Deliver.mountpoint(volume)  podman volume inspect  → the session tree on disk
#   Deliver::UNSHARE            podman unshare wrap    → [] (same-uid plain dir)
#   Session.running_ids         podman ps --filter     → [] (bwrap: no container)
# Usage: SPIKE_SESSIONS=<dir> ruby deliver-driver.rb <shotgun deliver args…>
#   the session tree for record volume "<slug>-<id>" is $SPIKE_SESSIONS/<id>
lib = File.expand_path("../../../lib", __dir__)
$LOAD_PATH.unshift(lib)
require "shotgun"
sessions = ENV.fetch("SPIKE_SESSIONS")
Shotgun::Deliver.singleton_class.send(:define_method, :mountpoint) do |volume|
  id = volume.split("-").last(3).join("-") # "<slug>-<id>": ids here are rtN
  id = volume[/-(rt\d+[a-z]?)\z/, 1] || id
  path = File.join(sessions, id)
  warn "spike: mountpoint(#{volume}) -> #{File.exist?(path) ? path : "nil (gone)"}"
  File.exist?(path) ? path : nil
end
Shotgun::Deliver.send(:remove_const, :UNSHARE)
Shotgun::Deliver.const_set(:UNSHARE, [].freeze)
Shotgun::Session.singleton_class.send(:define_method, :running_ids) { [] }
ARGV.replace(["deliver", *ARGV])
load File.expand_path("../../../exe/shotgun", __dir__)
