# Secrets in the workspace stay unreadable

**Status:** built 2026-12-05 on `cycle/unattended-app-readiness` (as proposed below).

**Priority:** P1 for unattended use (D2 in [unattended-app-readiness-roadmap.md](../unattended-app-readiness-roadmap.md)) · **Where:** new `lib/shotgun/mask.rb` (patterns, the launch-time walk, overlay argv), `lib/shotgun/paths.rb` (the overlay source check), `lib/shotgun/override.rb` (`mask`/`unmask` keys), `lib/shotgun/approval.rb` (unmasking is a grant), `lib/shotgun/launch.rb` (overlay flags in every profile), `lib/shotgun/plan.rb` (summary lines)

**Scenario:** a Rails repo keeps `.env`, `.env.local`, `config/master.key` and `config/credentials/production.key` in its working tree, gitignored. Outside git mode the whole tree is mounted read/write at `/workspace`, so the agent can `cat .env` and read the model, API and database keys in it. In git mode the clone holds no gitignored files, but `/host` is the checkout itself, read-only, so the same files are one `cat /host/.env` away. Together with open egress (D3) that is an exfiltration path in every profile.

**Proposal:** cover each secret file in the mounted tree with an empty read-only overlay, decided by the decision recorded on 2026-12-05 (mask, don't require git mode).

- **Mechanism.** Each masked file gets a read-only bind of one shared empty host file (`~/.cache/shotgun/empty`, mode 0444, created by shotgun and checked by `Paths` before every launch: a regular, empty file, no symlink, not `$HOME` or a protected path). Reads see an empty file; writes, `chmod`, `rm` and `mv` fail (`EROFS`/`EBUSY`), and the host file is untouched. A masked directory gets an empty read-only tmpfs with copy-up off, so nothing of the host directory shows through. `/dev/null` and podman's own `--security-opt mask=` were rejected: a `/dev/null` bind swallows writes silently, so the agent's `echo x > .env` "succeeds", and `mask=` is built on the same `/dev/null` bind.
- **Every profile, both modes.** The overlays target `/workspace/<path>` outside git mode and `/host/<path>` in git mode (the private clone only ever holds tracked files). `compose`, `gui` and `gui-compose` add their flags on top of the same base argv, so they inherit the overlays. Nested containers bind from inside the outer sandbox: a recursive bind of `/workspace` carries the overlays along, and the kernel refuses a non-recursive bind and an unmount from the nested engine's user namespace (the overlays are locked mounts there).
- **Patterns.** Built-in defaults: `.env`, `.env.*` (not `.env.example`, `.env.sample`, `.env.template`), `**/config/master.key`, `**/config/credentials/*.key`, private SSH keys (`id_rsa`, `id_dsa`, `id_ecdsa`, `id_ed25519`), `*.p12`, `*.pfx`, `.netrc`, `.git-credentials`, `.pgpass`. A pattern without a `/` matches a name at any depth; one with a `/` is anchored at the repo root, and `**` spans directories. Defaults mask files only, so a Python virtualenv named `.env/` keeps working.
- **`.pi-sandbox` keys.** `mask = ["secrets/", "*.jks"]` adds patterns (files or directories); it narrows the sandbox, so it needs no approval. `unmask = [".env.test"]` exposes files a default pattern would mask; exposing a secret is a grant, so it goes through `Approval` like a path or a profile pin, and a headless launch never approves it (exit 75). An explicit `mask` wins over `unmask`.
- **Launch-time resolution.** One walk of the tree per launch, `.git` pruned, symlinked directories not followed, a matched directory not descended. A matched symlink whose target is inside the repo masks the target; one that points outside the repo is left alone (its target isn't mounted) and named in the summary.
- **Visibility.** The pre-launch summary (and the `SHOTGUN_NO_LAUNCH` dry run) lists each masked path, each path exposed by `unmask`, and each symlink left alone.

**Limits (documented, not fixed):**

- Files created after launch are not masked: a `.env` the agent or a host tool creates mid-session is readable.
- A host program that saves a masked file by writing a new file and renaming it over the old one (many editors, `dotenv` tools) detaches the overlay for the rest of the session, so the new content is readable. In-place writes keep the overlay.
- Only the working tree is masked. A secret that was ever committed is in the git objects, readable with `git show` (and cloned into git mode's private clone).
- A tracked masked file looks emptied to git inside the sandbox; an agent that runs `git add -A` and commits would commit it empty.
- Hard links to a secret under another name are not found.
- A name containing `:` or `,` can't be expressed in podman's mount syntax; the launch is refused with the path named rather than leaving it readable.

**Tests:** unit tests for pattern matching, defaults and exceptions, symlinks, the overlay argv in every profile and in git mode, the `Paths` check on the overlay source, the `mask`/`unmask` keys and the approval record; CLI tests for the summary and the headless refusal of `unmask`; integration tests that `cat .env` yields nothing and writing to it fails while the host file is unchanged, in `repo`, git mode and `compose` (including a nested container binding `/workspace`).

**Open questions:**

- Should the walk skip large dependency trees (`node_modules/`)? Not for now: skipping makes them hiding places, and the cost is one directory listing per directory, like the git topology scan.
- Re-masking on the fly (watching for new files or host-side renames) would need a supervisor inside the sandbox; out of scope until an unattended run needs it.

## Decision

Built as proposed on `cycle/unattended-app-readiness` (D2 in the unattended app readiness roadmap) and archived 2026-12-05 at the cycle's wrap-up. Masking, not mandatory git mode, is the protection, and it applies in every profile and in git mode. The open questions above stay open as documented limits: files created after launch, a host-side save by rename and committed secrets aren't covered (README Known Limitations 7). The cycle's acceptance test (`test/shotgun/unattended_acceptance_integration_test.rb`) checks that `.env` and `.env.local` read as empty in an unattended `--agent claude` launch.
