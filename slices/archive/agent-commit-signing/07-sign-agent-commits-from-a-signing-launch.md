---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 30
axis: workflow step
analogue: none (team norm not established)
pr: ~
commits: [a27c0c2]
---

# Slice 07 — Sign agent commits from a signing launch

**Wave:** 3
**Depends on:** 03-opt-a-repo-into-signing, 04-hand-the-key-to-a-session-as-a-podman-secret, 05-report-signatures-on-delivery, 06-sign-commits-in-the-session-clone (and 01, 02 through them)
**Parallel with:** none
**Decisions:** D1, D10, D11, D13, D14 (end to end); every doc-facing decision (D1–D19)

**Job:** When the user launches a repo with `git = true` and `signing = true`, the agent's commits are signed by the agent key under the agent identity, `shotgun deliver` reports `all signed by agent key`, and no copy of the key is left in podman afterwards. The docs say exactly what the sandbox can now reach. Observed via the acceptance integration test, the dry run's argv, and `docs/profiles.md`.

**Done when:**
- For a signing plan, `Plan.for` puts `KeyTransport::DEFAULT.args(id)` into `RepoLaunch#key_args`, passes the key's `name`/`email` (not `GitDir.identity`'s, D11) to `Session.setup_command`, and passes `signing: {key_path: KeyTransport::DEFAULT.key_path(id)}`. `SHOTGUN_NO_LAUNCH=1` argv shows `--secret shotgun-signing-<id>,type=mount,target=/run/secrets/shotgun-signing-<id>,uid=65535,gid=65535,mode=0400`, and the setup script shows the four signing `git config` lines. Non-signing plans' argv is unchanged.
- `run_session` wraps the run in `KeyTransport.with_session(KeyTransport::DEFAULT, id, Signing.private_key_path)` when `plan.signing` and not `SHOTGUN_NO_LAUNCH`, using the **claimed** id (after a redraw, `Session.swap_id` has already rewritten argv). The secret is created after approval and claim, before `podman run`, and removed when the session ends.
- `SHOTGUN_INTEGRATION=1 … signing_acceptance_integration_test.rb`, with a tmp `HOME` key store and a fixture repo with `git = true`, `signing = true`, launches `--yolo <repo> -- sh -c 'git commit --allow-empty -m signed'`, then `exe/shotgun deliver <repo>`. Deliver prints `1 commit, signed by agent key`; the branch's commit has author and committer equal to the key's identity and `git verify-commit` succeeds with an allowed-signers file built from the store's `.pub`; `podman secret ls --filter name=shotgun-signing-<id>` is empty afterwards.
- Docs:
  - **`docs/profiles.md`**: under `### repo with git = true`, a "Signed agent commits" part covering what is handed in (the private key as a 0400 file at `/run/secrets/shotgun-signing-<id>`, readable by anything in the session; no host path or socket), where it lives on the host (Shotgun's store, protected; podman's file driver copy while a session runs), when the copy is removed (session end, `stop`, `clean`), D13's caveat that even allowlisted hosts can carry the key out, author and committer as the agent identity, the expiry rule (checked at launch only; usable through the date), and what the signature does and does not mean (from the pitch). Also the refusal under "Headless launches" (exit 2, `signing_key_missing`/`_expired`, JSON line, never 75), `signing` under "Overrides and approval" with the prompt line and D18, and `ssh-keygen` (`openssh-keygen`) in "The image contract" with the 127 message (D12).
  - **`docs/ARCHITECTURE.md`**: the `Plan.for` pipeline gains the signing key check and `KeyTransport.args`; the session lifecycle gains `with_session`; the delivery section gains the signature verdict; the file table gains `signing.rb`, `key_transport.rb` and `key_transport/podman_secret.rb`.
  - **`README.md`**: the git-mode section gains a short "signed commits" note pointing at `shotgun signing create` and `docs/profiles.md`.
  - **`docs/WORKFLOW.md`**: `shotgun signing create|status|remove` under Running, and the new integration tests under Testing.
  - **`test/shotgun/profiles_doc_test.rb`**: asserts the key guarantees' wording: the `/run/secrets` path, "readable inside", "allowlisted hosts can carry the key out", and "exit 2" for the refusal.
- `bundle exec rake` and `SHOTGUN_INTEGRATION=1 bundle exec rake` pass.

---

## Deliverables

### Plan threading — `lib/shotgun/plan.rb`

In the `override.git` branch (`:163-175`): `identity = key ? {name: key.name, email: key.email} : GitDir.identity(abs)`; `setup_command(…, signing: (key && {key_path: transport.key_path(id)}))`. `RepoLaunch.new` (`:190-204`) gets `key_args: (transport.args(id) if key)`, with `transport = Shotgun::KeyTransport::DEFAULT`. Extend the `Plan.for` doc comment with one paragraph on signing.

### Session lifetime — `exe/shotgun`

`run_session` (`:264-283`): wrap the existing `with_egress` block in `KeyTransport.with_session(…)` when `plan.signing && !ENV["SHOTGUN_NO_LAUNCH"]`. Update its doc comment and `launch_plan`'s. This is the only `exe/shotgun` region.

### Docs — `docs/profiles.md`, `docs/ARCHITECTURE.md`, `README.md`, `docs/WORKFLOW.md`

As listed under Done when.

---

## Tests

- `test/shotgun/plan_test.rb` (above `private`): a signing plan's argv carries the `--secret` flag exactly once and the setup script carries `user.email` = the key's email and `commit.gpgsign true`; a non-signing git plan's argv is unchanged.
- `test/shotgun/cli_signing_launch_test.rb` (append): the dry run's `would run:` shows the `--secret` flag, and no secret is created (fake `podman` on PATH records no `secret create`). With a forced generated-id clash, the secret name in argv equals the claimed id.
- `test/shotgun/signing_acceptance_integration_test.rb` (new, `SHOTGUN_INTEGRATION=1`): the end-to-end check above; uses `sandbox_repo` so its volume is removed.
- `test/shotgun/profiles_doc_test.rb`: the wording assertions above.

---

## Deployment

- **Order / rollout:** lands with the cycle branch. Needs the image rebuilt with `06`'s `openssh-keygen`. Users opt in per repo (`signing = true`) after `shotgun signing create` and registering the printed key on their forge as a signing key.
- **Data:** none migrated. New host state: `~/.local/share/shotgun/signing/`, created only by `signing create`.
- **Rollback:** revert the cycle merge. Repos with `signing = true` then fail `.pi-sandbox` parsing (unknown key) until the line is removed; leftover `shotgun-signing-*` secrets can be removed with `podman secret rm` (or `shotgun clean` before the revert).
- **Post-deploy verification:** `SHOTGUN_NO_LAUNCH=1 exe/shotgun --yolo <signing repo> sh` shows the signing summary line and the `--secret` flag; `exe/shotgun signing status` exits 0.
