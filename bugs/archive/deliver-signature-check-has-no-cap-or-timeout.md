# Deliver's signature check has no cap or timeout per session

**Severity:** low · **Where:** `lib/shotgun/deliver.rb:403-409` (the `git log` in `Deliver.signatures`)

For each ended signing session, deliver runs one `git log` over `base..sha` with the SSH verifier, and git spawns `ssh-keygen` per SSH-signed commit (`find-principals` and `verify`). The agent decides how many commits are in that range. `Open3.capture3` has no timeout and the count is not bounded, so a session with a very large number of signed commits makes deliver run a very large number of host processes, and delays delivery of the repo's other sessions, which are processed in turn.

**Repro:** have a signing session make tens of thousands of tiny signed commits, then run `shotgun deliver`.

**Impact:** low. Host-side slowness only, and only for a session whose own agent is hostile or runaway. The pragmatist challenged the fix: deliver already fetches and counts the whole `base..sha` range unbounded, so a huge session stalls regardless, and a fixed cap would make long legitimate sessions report an unexplained `signatures not checked` (see `deliver-signatures-not-checked-hides-reason`).

**Fix direction:** the user chose not to fix this in the agent commit signing cycle (disputed review finding); the human decides later. Options: skip verification above a bound (ideally with a stated reason), a timeout on the `git log` call, or leave as is.

## Decision

2026-12-17: Fixed with a timeout only on `cycle/signing-bug-fixes` (7411f1d). The human chose no commit-count cap. The per-session check now has a 60s timeout and the git process group, including ssh-keygen, is killed. The result is unchecked with reason "timed out", and delivery proceeds.
