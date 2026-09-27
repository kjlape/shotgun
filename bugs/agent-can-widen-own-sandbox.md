# The agent can widen its own sandbox through `.pi-sandbox`

**Severity:** high · **Where:** `lib/shotgun/plan.rb:16`

`.pi-sandbox` lives in the writable `/workspace` and is re-read on every launch with no trust check.

**Repro:** from inside the sandbox, the agent (or a prompt injection in repo content) edits `.pi-sandbox` to add home paths (see `home-path-blocklist-allows-host-exec.md`) or pin `profile = "gui-compose"`, or it adds a `Dockerfile`. The next `shotgun <repo>` applies the change silently.

**Impact:** the process being contained controls its own whitelist, including the Wayland socket and seccomp=unconfined.

**Fix direction:** keep trusted config outside the workspace, or ask for confirmation when the resolved plan changes since the last launch.
