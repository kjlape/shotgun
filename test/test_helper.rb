$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest/autorun"
require "shotgun"

# Keep the host's git config out of the tests' repos: a global init template
# (hooks, a HEAD that makes `git init -b` a "re-init") or signing settings
# would change what they build. Subprocesses, including exe/shotgun, inherit it.
ENV["GIT_CONFIG_GLOBAL"] = File::NULL
ENV["GIT_CONFIG_NOSYSTEM"] = "1"

# Every launch, dry runs included, records the repo's profile in
# ~/.config/shotgun/approvals.json (Approval.check), so a test that runs
# exe/shotgun under the real HOME would write to the user's own store. Point
# HOME at a throwaway dir for the whole run (tests that need a specific HOME
# still set their own). Rootless podman keeps its image/volume store and
# config under $XDG_DATA_HOME/$XDG_CONFIG_HOME, falling back to $HOME, so pin
# those to the real ones first: integration tests keep the prebuilt image.
# SHOTGUN_REAL_HOME is for tests that need a path that exists on the host
# but not in the sandbox (the user's own ~/.ssh), never for writing.
require "tmpdir"
require "fileutils"
SHOTGUN_REAL_HOME = ENV.fetch("HOME").dup.freeze
ENV["XDG_DATA_HOME"] = File.join(SHOTGUN_REAL_HOME, ".local", "share") if ENV["XDG_DATA_HOME"].to_s.empty?
ENV["XDG_CONFIG_HOME"] = File.join(SHOTGUN_REAL_HOME, ".config") if ENV["XDG_CONFIG_HOME"].to_s.empty?
test_home = Dir.mktmpdir("shotgun-test-home")
ENV["HOME"] = test_home
Minitest.after_run { FileUtils.rm_rf(test_home) }

# A test run from a herdr pane inherits HERDR_ENV, HERDR_SOCKET_PATH and
# HERDR_PANE_ID, and a launch would then report agent state into the
# developer's real pane (StateBroker::Herdr). Drop them for the whole run;
# tests that exercise herdr point these at a fake socket of their own.
ENV.keys.grep(/\AHERDR_/).each { |key| ENV.delete(key) }
