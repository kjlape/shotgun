$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "minitest/autorun"
require "shotgun"

# Keep the host's git config out of the tests' repos: a global init template
# (hooks, a HEAD that makes `git init -b` a "re-init") or signing settings
# would change what they build. Subprocesses, including exe/shotgun, inherit it.
ENV["GIT_CONFIG_GLOBAL"] = File::NULL
ENV["GIT_CONFIG_NOSYSTEM"] = "1"
