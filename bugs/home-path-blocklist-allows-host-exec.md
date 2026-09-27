# `.pi-sandbox` home paths use a blocklist, allowing host code execution

**Severity:** high · **Where:** `lib/shotgun/paths.rb:60`

Any `.pi-sandbox` path that starts with `~/.` and isn't on the short blocklist is accepted, and extra mounts are writable.

**Repro:** `paths = ["~/.bashrc", "~/.local/bin", "~/.config/systemd", "~/.config/autostart", "~/.npmrc"]`. All five are accepted. `~/.bashrc` resolves through a stow symlink into the dotfiles repo.

**Impact:** the agent can write shell rc files, user systemd units or binaries on `$PATH`, and the host runs that code later. This breaks "it cannot exec against the host".

**Fix direction:** use an allowlist and/or mount extra paths read-only.
