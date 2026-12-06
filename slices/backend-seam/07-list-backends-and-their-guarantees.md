---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 55
axis: entry method
analogue: none (team norm not established)
pr: ~
commits: ~
---

# Slice 07 — List Backends and Their Guarantees

**Depends on:** 01, 02, 03, 04, 05, 06
**Parallel with:** none (wave 3)

**Job:** When the user wonders what this host can sandbox with and what each backend promises, they run `shotgun backends` and read the per-backend table in `docs/profiles.md`. Observed via `exe/shotgun backends` printing the pitch's block for podman, and the docs' guarantee table with a single Podman column (D18, D20).

**Done when:**
- `exe/shotgun backends` on a host with podman prints the pitch's block, with the version from `podman --version` as major.minor (open question 9):
  ```
  podman   available   rootless 6.1
    keeps: repo-only writes, read-only host repo (git mode), secret masking,
           egress allowlist, resource limits, uid remap, image contract,
           nested engine (compose), gui socket, no host env,
           process/network/keyring isolation, signing key delivery
  ```
  It exits 0. With no podman on PATH it prints `podman   not available   podman is not installed`, still lists what podman keeps, and exits 0.
- `rg 'KeyTransport::DEFAULT' lib exe test` prints nothing (D2).
- `docs/profiles.md` has a "Backends and their guarantees" section: a 12-row table (one row per D3 guarantee, with when it is required per D4–D6) and one Podman column, all kept. It says how `--backend`/`--allow-backends` choose and restrict, that `.pi-sandbox` can never choose, and that a backend lacking a needed guarantee is refused, never downgraded. `profiles_doc_test.rb` checks that section.
- `bundle exec ruby -Itest test/shotgun/backend_seam_acceptance_test.rb` passes. With fake podman, it launches a repo, sees `backend: podman (rootless)`, finds the `backend` object in the record and the `launch` event, sees `podman` under BACKEND in `shotgun sessions`, stops the session through podman, and cleans it.
- `SHOTGUN_INTEGRATION=1 bundle exec rake` passes. The D14 gate is unmodified apart from the three moves below.

Implements D2 (removal), D18, D20.

---

## Deliverables

### Drop the global transport — `lib/shotgun/key_transport.rb`

Delete `DEFAULT` (`:103-106`) and update the module comment (`:5-7`): the backend names its transport (`Backend::Podman.key_transport`). First check `rg 'KeyTransport::DEFAULT' lib exe`: it must already be empty from 01, 03, 04 and 06.

### `shotgun backends` — `exe/shotgun`

- `dispatch` (`:10-27`): `when "backends" then backends(argv)`.
- A new `backends(argv)` after `sessions`. Extra arguments → `usage_error("backends takes no arguments")`. For each `Shotgun::Backend.all`, it prints the availability row and a `keeps:` line wrapped as in the pitch, with phrases from `Backend::GUARANTEES` in order. Returns 0.
- `USAGE` (`:1169-1174`): `| shotgun backends`. `help`: `backends                  list this host's sandbox backends and the guarantees each keeps`.

### Docs — `docs/profiles.md`, `docs/ARCHITECTURE.md`, `README.md`, `docs/STATUS.md`

- `docs/profiles.md`: the section above (D20), plus a line in "Overrides and approval" that `backend` is not a `.pi-sandbox` key. "Supervising sessions" (`:888`) gains `--allow-backends` with its `backend_not_allowed` refusal. It describes Podman's guarantees as Podman's, not as Shotgun's in general (pitch Problem).
- `docs/ARCHITECTURE.md`:
  - The opening paragraph and the pipeline add `Backend` (selection, availability, guarantee check, `render`).
  - The Files table gains `backend.rb`, `backend/guarantees.rb`, `backend/podman.rb` with its four companions, and `sandbox.rb`.
  - "Session lifecycle" and "Cleanup" say every podman step goes through the session's backend.
  - The `KeyTransport` paragraph and the signing invariant say "the backend's key transport", not `DEFAULT`.
  - A new invariant: the in-sandbox layout is a shared contract (D10), and no code outside `lib/shotgun/backend/podman*` starts, stops, lists or cleans podman resources for a session.
- `README.md`: `--backend`, `--allow-backends`, `shotgun backends` in the usage list.
- `docs/STATUS.md`: under "What's shipped", add `--backend`, `--allow-backends`, `shotgun backends`, and records naming their backend.

---

## Tests

- `test/shotgun/cli_backends_test.rb` (new): the exact block with a fake `podman --version` printing `podman version 6.1.4`. Without podman: the not-available row, exit 0. `backends extra`: exit 2.
- `test/shotgun/backend_seam_acceptance_test.rb` (new, fake podman on PATH as in `cli_lifecycle_test.rb`): launch → summary line, record and `launch` event `backend` object → `sessions` BACKEND `podman` → `stop` issues today's `stop --time 5` → `clean --yes` removes the record. The fake log has the same podman commands as the same run on master: Manager runs it on master as the baseline.
- `profiles_doc_test.rb`: a new test that the backends section names all 12 guarantees, "refused, never downgraded" (or the wording chosen), and that `.pi-sandbox` can't choose a backend.
- **Moves (D14 "may move"; same assertion, new reference):** `key_transport_test.rb:57` `test_default_is_the_podman_secret_backend` → `assert_equal SECRET, Shotgun::Backend::Podman.key_transport`. In `plan_test.rb:844` and `:893`, `transport = Shotgun::KeyTransport::DEFAULT` → `Shotgun::Backend::Podman.key_transport`. The Manager confirms these three before merging.
- **Gate (unmodified, must stay green):** the full list in 00-overview.

---

## Deployment

Not applicable. `shotgun backends` is a new read-only command, and the docs change with the code on the cycle branch, which lands whole.
