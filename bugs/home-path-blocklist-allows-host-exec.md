# `.pi-sandbox` home paths use a blocklist, allowing host code execution

**Severity:** high · **Where:** `lib/shotgun/paths.rb:60`

Any `.pi-sandbox` path that starts with `~/.` and isn't on the short blocklist is accepted, and extra mounts are writable.

**Repro:** `paths = ["~/.bashrc", "~/.local/bin", "~/.config/systemd", "~/.config/autostart", "~/.npmrc"]`. All five are accepted. `~/.bashrc` resolves through a stow symlink into the dotfiles repo.

**Impact:** the agent can write shell rc files, user systemd units or binaries on `$PATH`, and the host runs that code later. This breaks "it cannot exec against the host".

**Fix direction:** make the user approve what the repo asks for. Before launch, if `.pi-sandbox` requests home paths (or any other privileges), show the exact list and prompt the user to approve it. Save the approval in the user's config, keyed by repo and the exact requested set, so the next launch doesn't prompt again. If the request changes, prompt again (this also covers [agent-can-widen-own-sandbox](agent-can-widen-own-sandbox.md)). With no TTY to prompt on, refuse to launch. Add a flag (e.g. `--yolo`) that approves automatically, for users who opt out. The approval store must sit outside anything the sandbox can mount or write, so add it to `PROTECTED_DIRS`.
