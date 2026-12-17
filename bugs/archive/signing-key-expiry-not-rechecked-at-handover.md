# A signing key that expires between planning and handover is still handed to the session

**Severity:** low · **Where:** `lib/shotgun/key_transport.rb:72-79` (`current_bytes!`), `lib/shotgun/plan.rb:289-303` (`signing_key!`)

`Plan.signing_key!` refuses a missing or expired key at planning time. The handover re-check (D26) in `KeyTransport.current_bytes!` only fails when the key is missing or its fingerprint changed; it never calls `expired?` again. An approval prompt left open past the key's expiry date therefore still hands the session a key that `signing status` now reports as expired.

**Repro:** create a key that expires today (`shotgun signing create ... --expires 0d`), launch a `signing = true` repo, leave the approval prompt open past midnight, then approve. The session starts and signs with the expired key.

**Impact:** low. The window is the length of an approval wait, only the host user can cause it, and the key was valid when the launch was planned. The surprise is that the expiry the user set is not honored at the moment the key is actually used, and the commits are delivered signed by a key the host already considers expired.

**Fix direction:** gap, not a decision: the human decides whether expiry should be enforced at handover. If so, have `current_bytes!` (or `with_session`) raise `SigningRefused` with `reason: "signing_key_expired"` when `current.expired?(Date.today)`, reusing the wording in `signing_key!`, with a test that expires the key between planning and run.

## Decision

2026-12-17: Fixed on `cycle/signing-bug-fixes` (a73d3fd). The human decided expiry is enforced at handover. A key that expired since planning is now refused: exit 2, reason `signing_key_expired`, planning-time wording, with `expires` in the JSON line. Covered by a test that expires the key between planning and run.
