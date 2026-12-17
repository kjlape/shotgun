# A malformed key.json found at handover is a generic launch failure (exit 3), not a signing refusal (exit 2)

**Severity:** low · **Where:** `lib/shotgun/key_transport.rb:72-73` (`current_bytes!` calls `Signing.load`), `exe/shotgun:306-310` (`run_session` rescues)

`current_bytes!` calls `Signing.load`, which raises `Signing::Malformed` (a `Shotgun::Error`, `lib/shotgun/signing.rb:68`, `:98`, `:104`) when `key.json` was truncated or hand-edited after planning. `run_session` only maps `SigningRefused` to the exit-2 refusal path; any other `Shotgun::Error` falls to `rescue Shotgun::Error` and becomes `launch_failed`, exit 3, reason `launch_failed`. A missing or rotated key at the same point is a `SigningRefused` (exit 2, `signing_key_missing` or `signing_key_changed`).

**Repro:** plan a signing launch, and while the approval prompt waits, truncate `~/.local/share/shotgun/signing/key.json`. Approve. The launch exits 3 with the malformed-record message instead of 2 with a signing refusal reason.

**Impact:** low. A supervisor that branches on exit code and `refusal` reason sees a launch failure rather than a signing problem, and may retry instead of asking a human to fix the key store. Needs a store corrupted in the planning-to-handover window.

**Fix direction:** gap, not a decision: the human decides which exit code this should be. If it should be a refusal, rescue `Signing::Malformed` in `current_bytes!` and raise a `SigningRefused` (a new reason such as `signing_key_malformed`), or rescue it in `with_session`, with a test.

## Decision

2026-12-17: Fixed on `cycle/signing-bug-fixes` (a73d3fd). The human decided a malformed `key.json` at handover is a signing refusal: exit 2 with the new reason `signing_key_malformed`, not a launch failure (exit 3).
