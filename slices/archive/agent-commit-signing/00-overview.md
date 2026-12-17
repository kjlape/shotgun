---
status: completed
pitch: pitches/archive/agent-commit-signing.md
cycle_started: 2026-12-05
cycle_completed: 2026-12-05
audited: ~
---

# Signed agent commits with a dedicated agent key — Slice Overview

**Context:** Git-mode sessions already clone `/host` into a session volume and give the clone the user's own identity: `Plan.for` reads it with `GitDir.identity` (`lib/shotgun/git_dir.rb:350`) and `Session.setup_command` writes it into the clone (`lib/shotgun/session.rb:382-394`, called from `lib/shotgun/plan.rb:171-175`). Nothing is signed, and nothing about signing reaches the sandbox. This cycle adds a Shotgun-managed agent key store under `~/.local/share/shotgun/signing/` (`lib/shotgun/signing.rb`, new; a new `Paths::PROTECTED_DIRS` entry at `lib/shotgun/paths.rb:67-75`) with `shotgun signing create|status|remove` (`exe/shotgun` dispatch, `:10-26`); a `.pi-sandbox` `signing` key (`lib/shotgun/override.rb:26-30`, `:109-116`) gated by approval (`lib/shotgun/approval.rb:47-79`, `:163-173`) and refused without a usable key in `Plan.for`; a key-transport interface with one backend, a per-session Podman secret (`lib/shotgun/key_transport.rb` and `lib/shotgun/key_transport/podman_secret.rb`, new), wired into `Launch.podman_args` (`lib/shotgun/launch.rb:67-93`), the launcher's session lifetime (`exe/shotgun` `run_session`, `:264-283`), launcher-gone cleanup (`cleanup_session`, `:897-908`) and `shotgun clean` (`lib/shotgun/clean.rb:61`, `:90-122`); clone git config that signs as the agent; `openssh-keygen` in the default image (`container/Containerfile:6-10`) and the scaffold (`lib/shotgun/scaffold.rb:105-107`); and a host-side signature verdict in `shotgun deliver` (`lib/shotgun/deliver.rb:29-31`, `:138-196`, `:352-366`).

**Scope:** The agent key's lifecycle on the host, the `signing` opt-in for git-mode sessions, handing the key to a session as a transient Podman secret, signing in the clone, and reporting signatures on delivery, plus the docs for all of it. It does not touch sessions without `signing = true`, the non-git profiles, the egress proxy, GPG, passphrases, delivery-time signing or any forge API (pitch No Gos).

**Binding decisions:** [decisions.md](decisions.md) (D1–D19, made by the user on 2026-12-05) is settled. Every slice cites the decisions it implements. Nothing here adds a product or UX decision; the gaps found while slicing are listed under [Open questions for the human](#open-questions-for-the-human).

## Calibration

| Metric | Value | Source |
|---|---|---|
| PRs sampled | 0 PRs; the last 40 non-merge commits | `git log --no-merges -40` on master (this repo has no PR flow: cycles land as branches; `gh pr list` has nothing to measure) |
| Passed screen / failed | n/a | commits are not PRs, so there are no review rounds or fix tails to screen |
| Median / p75 merged LOC (passing) | n/a | non-test `lib/` `exe/` `container/` sizes of recent feature commits, as a sanity check: 17, 30, 52, 53, 59, 124, 135, 192, 276 |
| Inflation factor (passing) | 1.5× (default) | |
| Inflation factor (failing) | n/a | |
| Fix-tail rate | n/a | |
| Team norm | not established (<5 PRs; the 1.5× default is used) | |

Every estimate is bottom-up × 1.5 with `analogue: none (team norm not established)`. For a sense of scale, the previous cycle (`slices/archive/byo-cli-coding-agent/00-overview.md`, Size review) came in at 403 actual LOC against 495 estimated (0.81×), so these estimates probably err high.

## Prerequisites

| Prerequisite | Why it is needed | Delivered by | Status |
|---|---|---|---|
| Host `ssh-keygen` (OpenSSH) | `signing create` generates the key (D3); `deliver` verifies signatures (D14) | `01` (create, with an install hint when it is missing), `05` (verify, "signatures not checked" when it is missing) | verified present at `/usr/bin/ssh-keygen` on this host; the hint path covers hosts without it |
| `podman secret create NAME -` reading stdin, `--label` | the key reaches podman without touching argv or env (D1) | `04` | verified on podman 6.1.4: `podman secret create --label shotgun.session=<id> shotgun-signing-<id> - < key` |
| `--secret <name>,type=mount,target=/run/secrets/<name>,uid=65535,gid=65535,mode=0400` under `--userns=keep-id:uid=65535,gid=65535` | the key is a 0400 file owned by `dev` inside, nowhere under `/workspace`, `/home/dev` or `.pi` (D1) | `04` | verified: `-r-------- dev dev /run/secrets/shotgun-signing` in `localhost/shotgun-agent:latest` |
| `podman secret ls --filter name=<prefix>` | `shotgun clean` finds leftover secrets (D1) | `04` | verified: name filter works. **`--filter label=` is rejected on podman 6.1.4 ("invalid filter")**, so the sweep goes by the `shotgun-signing-` name prefix; labels are still set for `podman secret inspect --format '{{.Spec.Labels}}'` |
| `openssh-keygen` (Alpine apk) in the agent image | git's `gpg.format=ssh` signs through `ssh-keygen -Y sign` (D11, D12) | `06` | verified: in `localhost/shotgun-agent:latest` with `apk add openssh-keygen`, `git commit` with `user.signingkey=/run/secrets/…` (the private key file from the secret) wrote an `SSH SIGNATURE`. The current image has **no** `ssh-keygen` (checked) |
| `git log --format=%H%x09%G?%x09%GF` with `-c gpg.ssh.allowedSignersFile=<file>` | host-side verdict per commit (D14) | `05` | verified with host git 2.54.0: an SSH-signed commit reads `G` and `%GF` equals `ssh-keygen -lf <key>.pub`'s `SHA256:…`; an allowed-signers line `* <public key>` is enough |
| Podman's file secret driver keeps a copy of the secret data in `~/.local/share/containers/storage/secrets/filedriver/secretsdata.json` (0600) while the secret exists | at-rest copy during a session; already under the protected `.local/share/containers` | `04` (removal), `07` (docs) | verified: a marker written with `secret create` is in that file, and gone after `secret rm` |
| New `Paths::PROTECTED_DIRS` entry `.local/share/shotgun` | no `.pi-sandbox` path may reach the store (D2; AGENTS.md hard rule) | `01` | planned |

## Ship Sequence

The developer brief asks for AGENTS.md waves (thin foundation, parallel middle, wiring and docs last) rather than this skill's strictly ordered sequence; see Procedure departures. Every slice still has an observable "done when".

| Wave | # | Slice | Est LOC | Analogue | Job step (when / actor / progress / observed via) |
|---|---|---|---|---|---|
| 1 | 1 | `01-create-and-show-the-agent-signing-key` | 195 | none (team norm not established) | when the user runs `shotgun signing create --name … --email …`, a key exists in Shotgun's store and its public half is printed for the forge; `shotgun signing status` shows it (exit 0) or its absence (exit 1) |
| 2 | 2 | `02-remove-the-agent-signing-key` | 55 | none | when the user runs `shotgun signing remove` (y on a TTY, or `--yes`), the key is gone and the output says to remove it from the forge too |
| 2 | 2 | `03-opt-a-repo-into-signing` | 120 | none | when a repo sets `signing = true`, the user approves once and the summary shows the signing line; a missing or expired key refuses with exit 2 and names the fix (headless: a JSON line too) |
| 2 | 2 | `04-hand-the-key-to-a-session-as-a-podman-secret` | 180 | none | when a session is handed the key, it is a 0400 file at `/run/secrets/shotgun-signing-<id>` only while that session lives; no `shotgun-signing-*` secret survives the session, a launcher-gone `shotgun stop`, or `shotgun clean` |
| 2 | 2 | `05-report-signatures-on-delivery` | 90 | none | when the user delivers a signing session, each branch line says how many commits are signed by the agent key, unsigned, or signed by something else |
| 2 | 2 | `06-sign-commits-in-the-session-clone` | 30 | none | when the clone is set up for signing, every agent commit is SSH-signed as the agent identity; an image without `ssh-keygen` exits 127 with a clear message |
| 3 | 3 | `07-sign-agent-commits-from-a-signing-launch` | 30 + docs | none | when the user launches a `signing = true` repo, the agent's commits arrive signed and `shotgun deliver` says `all signed by agent key`; docs describe what the sandbox can now reach |

Total estimate: ~700 LOC (non-test, non-doc). Median `est_loc`: 90.

### Dependency graph and waves

```
            01 create + status (store, Key, PROTECTED_DIRS, signing CLI)
   ┌─────────┬──────────┼───────────┬────────────┐
   02        03         04          05           06
 remove   opt-in gate  transport  deliver     clone config
   │      (Plan.signing, (KeyTransport, verdict   + image
   │       record)      secret)                 (setup_command)
   │         └──────────┴─────┬─────┘────────────┘
   │                          07 wire plan + run_session, docs
```

- **Wave 1:** `01`. It is the one thing every other slice reads: `Shotgun::Signing.load` → `Signing::Key` (fingerprint, public key, identity, dates, `expired?`, `days_left`, `summary`, `to_record`), `Signing.private_key_path`, and the test store fixture `test/signing_helper.rb`.
- **Wave 2:** `02`, `03`, `04`, `05`, `06` in parallel, five Builders. Each owns disjoint files except `exe/shotgun`, where each owns different methods (table below). None needs another wave-2 slice's code to merge: `04` and `06` take the session id and key path as parameters instead of reading `Plan#signing`; `05` keys off the record's `"signing"` hash, whose shape D16 fixes, and its tests build such records directly.
- **Wave 3:** `07` threads `Plan#signing` (from `03`) into `KeyTransport` (from `04`) and `Session.setup_command(signing:)` (from `06`), wraps `run_session` in the transport's session lifetime, adds the end-to-end acceptance test, and writes every doc change. Docs live only here so no wave-2 slice fights over `docs/profiles.md`.

### Shared files and how conflicts are avoided

| File | Slices | Regions each one owns | Conflict handling |
|---|---|---|---|
| `exe/shotgun` | 01 (W1); 02, 03, 04, 05 (W2); 07 (W3) | 01: the `when "signing"` dispatch line, `signing`/`signing_create`/`signing_status` (new methods placed right after `scaffold`, before `deliver`), `USAGE`/`help` lines. 02: the `when "remove"` arm inside `signing` and a new `signing_remove` method placed after `signing_status`; the `USAGE`/`help` text for remove. 03: one new `rescue Shotgun::SigningRefused` clause in `launch_command` between the `Profile::NotAllowed` and `Shotgun::Error` rescues (`:120-131`). 04: `cleanup_session` (`:897-908`) body, `clean_plan` (`:650-689`) and `clean_everywhere` (`:695-716`) additions. 05: the one `mark_delivered` call in `deliver_repo` (`:559`), only if D15's optional record is kept. 07: `run_session` (`:264-283`). | Different methods, at least ~40 lines apart, so git's 3-way merge is clean. In wave 2 only 02 touches `USAGE`/`help`. The Manager merges wave-2 branches one at a time and runs `bundle exec rake` after each. If a hunk still conflicts, keep both sides; no slice deletes another's lines. |
| `lib/shotgun/plan.rb` | 03 (W2), 07 (W3) | 03: `Plan` struct field `signing`, the key check before `Approval.request`, the request argument, summary lines, `Plan.new`. 07: `RepoLaunch` `key_args`, the identity/`setup_command(signing:)` branch at `:163-175`. | Serialized: 07 depends on 03. |
| `test/shotgun/plan_test.rb` | 03, 07 | each appends its own tests above `private` (see the note in `slices/archive/byo-cli-coding-agent/00-overview.md` Build notes about tests below `private` never running) | Serialized. |
| `lib/shotgun/signing.rb` | 01 (owner), 02 | 02 appends `Signing.remove` after `Signing.create` | Only 02 touches it in wave 2. 03 puts its refusal error in `lib/shotgun/error.rb` and its check in `plan.rb`, so it does not touch this file. |
| `test/shotgun/cli_signing_test.rb` | 01 (owner), 02 | 02 appends remove tests | Only 02 in wave 2. |
| `lib/shotgun.rb` | 01, 04 | 01 adds `require_relative "shotgun/signing"` right after `"shotgun/approval"`. 04 adds `require_relative "shotgun/key_transport"` right after `"shotgun/egress"` | Different anchor lines, and 01 merges first. |
| `lib/shotgun/session.rb` | 06 only | `setup_command` | 05 must not change `mark_delivered`; its optional record goes through a `Deliver` helper. |
| `test/signing_helper.rb` | 01 creates; 03, 04, 05, 07 require it | read-only after 01 | A fixture change needed later goes in the slice's own test file. |
| `docs/profiles.md`, `docs/ARCHITECTURE.md`, `README.md`, `test/shotgun/profiles_doc_test.rb` | 07 only | all | No wave-2 slice edits docs. |

Every other file has a single owner: `paths.rb` (01); `override.rb`, `approval.rb`, `error.rb`, `lifecycle.rb` (03); `key_transport.rb`, `key_transport/podman_secret.rb`, `launch.rb`, `clean.rb` (04); `deliver.rb` (05); `session.rb`, `container/Containerfile`, `scaffold.rb` (06).

## Slice Audit

| Slice | Minimal | Sufficient | Right-sized | Floor (actor / axis / buys) | Notes |
|---|---|---|---|---|---|
| `01` | yes: store, create, status, protected dir; all D2–D5, D7, D10 (status half) | yes, alone | 195 ≤ 200 (bottom-up ~130) | user setting up the key / none / skeleton | `status` is kept here because it is the read path (`Signing.load`) every later slice uses, and it proves `create`. If the build runs over 200, split `status` into its own commit within the slice, not a new slice |
| `02` | yes: D6 | with 01 | 55 | user retiring the key / operation / droppable, reorderable | |
| `03` | yes: D8, D9, D10 (summary), D13 (summary line), D16, D17, D18, D19 | with 01 | 120 | user opting a repo in, supervisor parsing a refusal / business rule / every later launch-time slice reads `Plan#signing` | Approval, summary and refusal are one launch gate: one `plan_test` group checks a planned signing launch end to end. Judgment call: kept as one slice because every part edits the same `Plan.for` lines |
| `04` | yes: D1 | with 01 | 180 | user and operator (no key copy left behind) / workflow step / the transport interface is reusable by future backends | The whole secret lifetime (create, mount, end, launcher-gone, clean) is one observation: no `shotgun-signing-*` secret outlives its session |
| `05` | yes: D14, D15 | with 01 (key fixture only) | 90 | user delivering / workflow step / droppable | D15's optional `"signatures"` record is the first thing to cut if tight |
| `06` | yes: D11, D12 | with 01 (key fixture only) | 30 | agent commits / workflow step / parallelism | Below the merge floor's 40 LOC, but kept apart from 07 so it builds in wave 2 (developer brief: parallelism); it has its own done-when (a signed commit from the setup script) |
| `07` | yes: threads 03+04+06, acceptance, docs | with 03, 04, 05, 06 | 30 + docs | user launching a signing repo / workflow step / — | This is the wave-3 wiring slice the developer brief asks for. Its job is the pitch's outcome, checked by one acceptance test |

**Procedure departures:**

- **Review and bet:** `pitches/.reviews/agent-commit-signing.md` does not exist. `stress-test-pitch` was **not run**: the user explicitly skipped the stress-test review and approved the bet on 2026-12-05 (recorded in [decisions.md](decisions.md), header). No review is claimed to have passed.
- **Waves instead of a strictly ordered ship sequence:** the skill rules out foundation/parallel/wiring waves. The developer brief and AGENTS.md ("Wave 1 is the foundation, the middle waves run in parallel, and the last wave wires things together") override that. Each slice still has an observable "done when" and tests. Wave-2 slices `04` and `06` are observable through their own integration tests, not yet through a real `shotgun` launch, until `07`.
- **Docs only in the last slice:** AGENTS.md asks for `docs/profiles.md` to change with the reach. The reach (`04`'s `--secret` flag) only appears in a real launch argv once `07` wires it, and `07` carries all the docs. The cycle branch lands whole, so master never has the reach without the docs.
- **Calibration** uses commits, not PRs: this repo has no PR flow.
- **Decision touchpoints:** checked against the code. Corrections: `.pi-sandbox` keys are at `lib/shotgun/override.rb:26-30` (struct, `ALLOWED_KEYS`), `:38-86` (`load`) and `:109-116` (`resolve`), not `:317-404`; `with_egress` runs `exe/shotgun:356-374`; `USAGE` is `:932-938` and `help` `:946-961`; `Clean.session_plan` is `clean.rb:90-118`; `Deliver.prepare` is `deliver.rb:138-186`. All other cited lines match within a line or two.

**Verdict:** Seven slices, one foundation, five parallel, one wiring-plus-docs. Each slice is minimal and, with its declared dependencies, sufficient. No Rabbit Hole is crossed: no passphrase, no host agent or socket, no new host path visible to the sandbox (the key arrives as a Podman secret; the store is newly protected), no delivery-time signing, no forge API, one key per user.

## Risks & Checkpoints

| Risk | Affects | Mitigation | Checkpoint |
|---|---|---|---|
| Podman's file driver holds a plaintext copy of the key in `~/.local/share/containers/storage/secrets/filedriver/secretsdata.json` while the secret exists | 04, 07 | Removed in the `ensure`, by launcher-gone `stop`, and by `clean`; the dir is already in `PROTECTED_DIRS`; `07` documents it next to the at-rest store | `04` integration test: after teardown `podman secret ls --filter name=shotgun-signing-<id>` is empty |
| `podman secret ls --filter label=` is unsupported on podman 6.1.4 | 04 | Sweep by name prefix `shotgun-signing-` and the id in the name, never by label | `04` unit test with a fake podman; integration test on the real podman |
| A launch killed between `secret create` and `podman run` leaves a secret | 04 | the `ensure` covers exceptions; SIGKILL is covered by `shotgun stop` (launcher gone) and `shotgun clean` | `04` clean test: an ended session's secret is planned for removal; a `starting`/`running` session's is kept |
| Session id redraw in `Session.claim` | 04, 07 | The secret name and key path contain the id, planned into argv and the setup script; `Session.swap_id` (`session.rb:257`) rewrites every argv string, and `with_session` uses the claimed id | `07` CLI test with a forced id clash: argv and secret name agree |
| Verifying signatures runs host `ssh-keygen -Y verify` on agent-written signature bytes | 05 | Only objects already fetched into the host repo (after `check_clone` and `transfer.fsckObjects`); the allowed-signers file is a 0600 temp file outside the repo; `gpg.ssh.program` pinned to `ssh-keygen` | `05` unit tests use a real local repo; documented in `07` |
| Host git config could sway the verdict (`gpg.ssh.revocationFile`, another `allowedSignersFile`) | 05 | `-c` overrides for the allowed-signers file and program; a stray revocation file can only turn `G` into something else, so a commit reads as "other", never falsely as "agent" | `05` test with `GIT_CONFIG_GLOBAL` pointing at a config that names another allowed-signers file |
| The store must follow `$HOME`, not `$XDG_DATA_HOME`: `test/test_helper.rb` pins `XDG_DATA_HOME` to the real one for podman | 01 | `Signing.dir` is `Paths.home` + `.local/share/shotgun/signing` (D2), never XDG | `01` test: with a tmp `HOME` the store lands under it |
| Custom images (`image`/`containerfile`) without `ssh-keygen` | 06, 07 | Setup script exits 127 with a message (D12); the image contract docs say so | `06` test: script text carries the check; integration on an image without it |
| Wave-2 slices merge in any order into the cycle branch | all | Disjoint files and methods (table above); the Manager runs `bundle exec rake` after each merge | Manager's merge log |
| The open questions below change wording or exit codes | 01, 02, 05 | Builders ask the Manager before implementing those branches; tests for them are written after the answer | the human answers |

### Ship checkpoints

- [x] After 01: `HOME=$(mktemp -d) exe/shotgun signing create --name "Test agent" --email agent@example.com` prints a fingerprint and an `ssh-ed25519 …` line; `exe/shotgun signing status` exits 0, and exits 1 under an empty `HOME`
- [x] After 02: `exe/shotgun signing remove --yes` removes the store files and says to remove the key from the forge
- [x] After 03: `SHOTGUN_NO_LAUNCH=1 exe/shotgun --yolo <git+signing repo> sh` prints `signing: agent key SHA256:… as … <…>, expires …`; with no key it exits 2 with no `usage:` line; `--headless` adds `{"headless":"refused","reason":"signing_key_missing",…,"exit_code":2}`
- [x] After 04: `SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest test/shotgun/key_transport_integration_test.rb` reads the key at `/run/secrets/shotgun-signing-<id>` and leaves no secret behind
- [x] After 05: `bundle exec ruby -Itest test/shotgun/deliver_test.rb -n /signature/` passes for every D15 wording
- [x] After 06: the image is rebuilt (`podman build -t localhost/shotgun-agent:latest container/`); `SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest test/shotgun/signing_clone_integration_test.rb` shows an `SSH SIGNATURE` on an agent commit
- [x] After 07: `SHOTGUN_INTEGRATION=1 bundle exec rake` passes, including `signing_acceptance_integration_test.rb`
- [x] Final: the pitch's outcome, "agent commits should show up as Verified, under an identity that is clearly the agent's and not mine, without giving the sandbox anything of mine": a `signing = true` launch commits as the agent identity, `shotgun deliver` reports `all signed by agent key`, and `podman secret ls` lists no `shotgun-signing-*` afterwards
- [x] Size review: fill each slice's `pr`/`commits`; record actual non-test LOC against `est_loc` here and carry the ratios into the next cycle's calibration

## Architecture Conventions

- **Functional core:** `Signing::Key` and its date math, `Signing.parse_expires`, `KeyTransport::PodmanSecret.name/key_path/args` (pure functions of the session id), `Deliver.signature_label`, and `Session.setup_command(signing:)`'s script text are pure and unit-tested like `Egress.summary_lines` and `Agent.wrapper`.
- **Imperative shell:** `Signing.create/load/remove` (host files and `ssh-keygen`), `PodmanSecret.prepare/teardown/list/remove` (podman, injected as a `podman:` callable like `Egress.start`'s), `Deliver.signatures` (host git and a temp file), and `exe/shotgun` (flags, prompts, output, exit codes).
- **Planning stays podman-free:** `Plan.for` only names the secret and the in-container key path (like `Egress.resolve` names the network); the CLI creates the secret after approval and the record claim, right before `podman run`, and removes it in an `ensure`, the way `with_egress` handles the proxy. `SHOTGUN_NO_LAUNCH` creates nothing.
- **The key-transport interface (D1)** lives in `lib/shotgun/key_transport.rb`: a documented duck type (`key_path(id)`, `args(id)`, `prepare(id, key_path, podman:)`, `teardown(id, podman:)`, `list(podman:)`, `remove(handle, podman:)`), `KeyTransport::DEFAULT = PodmanSecret`, and `KeyTransport.with_session(transport, id, key_path) { }`. Plan, CLI and Clean talk only to that interface, so a future backend is a new file under `lib/shotgun/key_transport/` plus a `DEFAULT` choice.
- **Hard rule:** no host path reaches the sandbox for signing. The store joins `Paths::PROTECTED_DIRS` (`.local/share/shotgun`), with a `paths_test.rb` case, so no `.pi-sandbox` `paths` entry can name it or an ancestor.
- **Records and approvals add keys only when set:** `"signing" => true` in the approval record, `"signing" => {…}` in the session record (D8, D16), so older approvals and records are unchanged.
- **Exit codes** follow `Lifecycle` (`lifecycle.rb:32-34`): refusals are 2 with an exit-record `refusal` token, never 75 (D9).

## Open questions for the human

**Answered 2026-12-05:** all five questions below are settled as D20–D25 in [decisions.md](decisions.md). D25 keeps the optional D15 record.

None of these is covered by D1–D19. Builders must not guess them; each slice that meets one asks the Manager first.

1. **`--expires` in the past (`signing create --expires 2020-01-01`):** refuse it as a usage error (exit 2), or create a key that is already unusable? And is `0d` (usable through today only) allowed? (Affects `01`.)
2. **`signing remove` when no key exists:** exit 0 with "no agent signing key" (idempotent, script-friendly), or exit 1 like `status`, or 2 as a refusal? (Affects `02`.)
3. **D15 wording for cases it doesn't show:** a single commit that is unsigned (`1 commit, unsigned`? `1 commit, none signed`?), a single commit signed by another key (`1 commit, not signed by agent key`?), and several commits all signed by other keys (`2 commits, none signed by agent key`, or the general form `2 commits, 2 not signed by agent key`?). (Affects `05`.)
4. **Fingerprint display:** the pitch's examples abbreviate it (`SHA256:Qm4v…9xT`). Print the full `SHA256:…` fingerprint everywhere (it is what users compare with the forge), or abbreviate it in the launch summary only? (Affects `01`, `03`.)
5. **D4's "host git user.email" for the create warning:** compare against the global identity only (`git config --global user.email`), or the identity as resolved from the directory `create` runs in (global plus that repo's local config)? (Affects `01`.)

## Closing notes (2026-12-05)

### What landed

Slices 01-07 on `cycle/agent-commit-signing`, plus the review fixes:

- `shotgun signing create|status|remove`, a protected key store under `~/.local/share/shotgun/signing/`, and `signing = true` in `.pi-sandbox` behind approval, refused (exit 2) without a usable key.
- The key reaches a session only as a per-session Podman secret (`/run/secrets/shotgun-signing-<id>`), removed however the session ends and swept by `shotgun clean`.
- Agent commits in the session clone are SSH-signed as the agent identity; `shotgun deliver` reports a signature verdict per branch against the session record's key.
- Review fixes: git's gpg and x509 verifiers are pinned to a no-op when deliver checks signatures, `signing remove` deletes a malformed store and sweeps ended sessions' key copies, key-store problems print without the usage line, the key is re-checked at handover (removed or rotated since planning refuses with exit 2) and a stale same-named secret is replaced, and the two PATH-lookup helpers are shared.

### Adversarial review

Verdict SHIP-WITH-CAVEATS: 3 of 3 reviewers (auditor, adversary, pragmatist) said ship, 0 critical findings, 4 warnings and 7 info. Seven cross-validated findings were fixed (above). The user chose to leave two disputed findings unfixed this cycle, filed as bugs:

- `deliver-signatures-not-checked-hides-reason`: `signatures not checked` doesn't say why.
- `deliver-signature-check-has-no-cap-or-timeout`: signature verification runs one `git log` over the agent's whole range with no cap or timeout.

Known gaps found while closing, filed as bugs and left for the human to decide: `signing-key-expiry-not-rechecked-at-handover`, `signing-key-malformed-at-handover-exits-3`, `signing-remove-without-key-skips-secret-sweep`.

### Size actuals vs estimates

Non-test `lib/`, `exe/` and `container/` changes: 981 insertions, 60 deletions across 17 files (`git diff --stat master...cycle/agent-commit-signing -- lib exe container`), against the ~700 LOC estimate: about 1.4x gross insertions (comments and doc comments included; review-fix commits are in the total). Per-slice actuals were not recorded; `exe/shotgun` (271 lines changed) and `lib/shotgun/signing.rb` (234) carried most of it. The 1.5x default inflation factor held.
