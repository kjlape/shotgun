# `~/.config/herdr` can be whitelisted into the sandbox because it is not in `PROTECTED_DIRS`

**Severity:** serious · **Where:** `lib/shotgun/paths.rb:61` (`Paths::PROTECTED_DIRS`)
**Estimated effort:** dime
**Estimated value:** hamilton

`Paths::PROTECTED_DIRS` has no entry for `.config/herdr` (or `.local/state/herdr`), so `Paths.expand_and_validate` accepts `~/.config/herdr` and anything under it, including herdr's API socket, as a `.pi-sandbox` entry. AGENTS.md's hard rule is that nothing may widen what the sandbox can see without a matching check in `lib/shotgun/paths.rb`; the herdr config and socket directory is host-control state of the same kind as `.pi` and `.config/shotgun`, and has no check. Found by the herdr interface spike (`spikes/herdr-interface/findings.md`, Q5 item 5, on branch `cycle/herdr-interface-spike`).

**Repro:** with a throwaway `$HOME` containing `.config/herdr`, `.local/state/herdr` and a scratch repo, run `HOME=<tmp> ruby -I lib -e 'require "shotgun/paths"; p Shotgun::Paths.expand_and_validate(repo, ["~/.config/herdr"])'`. Verified on master: it returns `["<home>/.config/herdr"]` and `["~/.local/state/herdr"]` expands the same way, while `"~/.config/gh"` raises "refusing to whitelist a protected path". `Paths.validate_repo` also accepts `~/.config/herdr` as the repo directory itself (not only as a whitelist entry).

**Impact:** a committed `.pi-sandbox` can ask for herdr's config dir, which holds the per-session control sockets (`~/.config/herdr/sessions/<name>/herdr.sock`, `herdr.sock`). The spike states that this socket is herdr's whole control surface (the same one `herdr pane run`, `pane send` and `workspace` use) and that a holder could type into any pane on the host, including the operator's shell; it did not try this and did not widen any mount. The only barrier today is the user's approval prompt for `~/...` entries (`Approval.check`), so this is a missing defense-in-depth layer, not a demonstrated escape. Affects anyone running herdr (or sharing a repo whose `.pi-sandbox` they have not read carefully). Not fixed.

**Fix direction:** add `.config/herdr` and `.local/state/herdr` to `PROTECTED_DIRS` (ancestors such as `~/.config` are already refused because of existing entries). Add a `paths_test.rb` case that both entries are refused as `.pi-sandbox` entries and as the repo, and that a symlink to either is refused. Update `docs/profiles.md` if it lists the protected paths (`profiles_doc_test.rb` checks some of its wording).

## Open Questions

- Whether a herdr socket under the whitelisted dir would actually be usable from inside the sandbox (socket bind via a directory mount, SELinux label, uid mapping) was not tested; the spike only showed the path validates.
- Other host tools that keep control sockets or config under `~/.config` or `~/.local/state` are likely to have the same gap; out of scope here.

## Decision

Fixed on `cycle/bug-sweep-2026-10-23` (af5a9ee). `.config/herdr` and `.local/state/herdr` are in `Paths::PROTECTED_DIRS`, so they are refused as `.pi-sandbox` entries, as the repo, via symlinks, and (for `~/.local/state`) as an ancestor. Tests in `paths_test.rb` fail without the change; `docs/profiles.md` names both dirs. Other host tools with control sockets under `~/.config` or `~/.local/state` may have the same gap and are not covered.
