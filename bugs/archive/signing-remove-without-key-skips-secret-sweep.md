# `signing remove` with no key does not sweep orphaned key copies

**Severity:** low · **Where:** `exe/shotgun:589-592` (the `key.nil?` early return in `signing_remove`), `exe/shotgun:606` (`signing_sweep_secrets`)

When a key exists, `signing remove` deletes the store and then calls `signing_sweep_secrets`, which removes `shotgun-signing-*` Podman secrets of ended sessions (including SIGKILLed launchers' leftovers). When there is no key (D21: prints `no agent key`, exit 0), it returns before the sweep. A copy of a previously removed key, left by a SIGKILLed launcher, stays in Podman's secret store until `shotgun clean` for that repo, or `shotgun clean --everywhere` if the record is gone.

**Repro:** start a signing session, remove the key (`shotgun signing remove --yes`) while it runs, SIGKILL the launcher (its `ensure` never runs), then run `shotgun signing remove` again. It says `no agent key`; `podman secret ls` still shows `shotgun-signing-<id>`.

**Impact:** low. Residual private-key material sits in Podman's file secret store with no message pointing at it, which matters most to someone rotating a key they think is compromised. No sandbox path to it.

**Fix direction:** gap, not a decision: the human decides whether the no-key case should sweep. Options: run `signing_sweep_secrets` in the no-key branch too (keeping exit 0), or print a line pointing at `shotgun clean --everywhere`.

## Decision

2026-12-17: Fixed on `cycle/signing-bug-fixes` (29cc7a9). The human chose to sweep anyway. With no key, `signing remove` still prints `no agent key` and exits 0, but also sweeps ended sessions' leftover key copies (running sessions are untouched) and reports the count.
