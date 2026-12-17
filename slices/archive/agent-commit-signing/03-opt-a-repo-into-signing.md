---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 120
axis: business rule
analogue: none (team norm not established)
pr: ~
commits: [ef38258]
---

# Slice 03 — Opt a repo into signing

**Wave:** 2
**Depends on:** 01-create-and-show-the-agent-signing-key
**Parallel with:** 02, 04, 05, 06
**Decisions:** D8, D9, D10 (summary half), D13 (summary line), D16, D17, D18, D19

**Job:** When a repo's `.pi-sandbox` sets `git = true` and `signing = true`, the user approves the signing grant once and every launch's summary shows `signing: agent key … as … <…>, expires …`. With the key missing or expired, the launch is refused before any prompt with exit 2 and the fix named, and a headless supervisor also gets a JSON reason. Observed via the dry run's summary, the approval prompt, stderr, and the `exit` event.

**Done when:**
- `.pi-sandbox` accepts `signing` as a TOML boolean (anything else → error naming the key). `signing = true` without `git = true` → `.pi-sandbox: signing = true needs git = true` from `Override.resolve` (D18), which `shotgun detect` also reports.
- With a usable key, `SHOTGUN_NO_LAUNCH=1 exe/shotgun --yolo <repo> sh` prints, right after the `private clone:` line, `signing: <Key#summary>` (D10: `, in N days` when ≤7 days left). When the egress policy is not enabled, the next line is `signing: egress is open, so the key can be copied out of this session; --egress or .pi-sandbox [egress] narrows that` (D13). Under `--egress` that line is absent.
- The approval request carries `signing`: its record gains `"signing" => true` only when set (D8), so a saved approval without signing is unchanged for repos that don't opt in. Its prompt line is exactly `signing: hands the agent signing key to the session (readable inside it); commits signed as the agent identity`. Rotating the key (a new fingerprint) does not re-prompt.
- With no key, or an expired one (dry run included, D19), the launch is refused inside `Plan.for`, before `Approval.request`, so `--headless` exits **2, never 75** (D9):
  - stderr: `shotgun: <message>` naming the fix (`shotgun signing create …`; for an expired key, `shotgun signing remove` first) and no `usage:` line;
  - `--headless` adds one stderr JSON line `{"headless":"refused","reason":"signing_key_missing"|"signing_key_expired","repo":…,("expires":…),"exit_code":2}`;
  - the `exit` event carries `"reason" => "refused"`, `"refusal" => "signing_key_missing"|"signing_key_expired"` and, when expired, `"expires"`.
- `Plan#signing` is the `Signing::Key` for a signing launch, nil otherwise. The session record and `launch` event carry `"signing" => key.to_record` (fingerprint, public key, name, email, expires; never the private key) only for signing launches (D16).
- There is no CLI flag for signing (D17).
- `bundle exec rake` passes.

This slice does not yet change argv or the clone: `04`, `06` and `07` do that.

---

## Deliverables

### Override key — `lib/shotgun/override.rb`

`signing` joins the `Override` struct and `ALLOWED_KEYS` (`:26-30`), is parsed in `load` like `git` (`:63-66`, booleans only; the missing-file default at `:40` gains `signing: false`), and `resolve` (`:109-116`) raises D18's message when `signing && !git`. Update the struct comment.

### Approval — `lib/shotgun/approval.rb`

`SIGNING_LINE` beside `GIT_LINE` (`:12`); `Request` gains `:signing` (`:47-48`); `to_record` merges `"signing" => true` only when set (`:56-68`); `lines` adds `SIGNING_LINE` right after `GIT_LINE` (`:71-79`); `Approval.request(…, signing: false)` (`:163-173`). Since `signing` needs `git`, a request always exists already.

### Refusal — `lib/shotgun/error.rb`

```ruby
# A signing launch with no usable agent key. Its own class so the CLI prints no usage line,
# tags the exit event, and gives headless callers a JSON reason (exit 2, never 75: no approval can create a key).
class SigningRefused < Error
  attr_reader :reason, :repo, :expires    # reason: "signing_key_missing" | "signing_key_expired"
  def to_json_line = JSON.generate("headless" => "refused", "reason" =>, "repo" =>, ("expires" =>), "exit_code" => 2)
end
```

### Plan — `lib/shotgun/plan.rb`

- `Plan` struct (`:33-35`) gains `:signing` (comment: the `Signing::Key` handed to the session; nil without `signing = true`).
- In `Plan.for`, right after `Override.resolve`/`Profile.restrict!` and before `Approval.request` (`:153`): when `override.signing`, `key = signing_key!(abs, today: Date.today)` (a private helper here, not in `signing.rb`): `Signing.load` → nil raises `SigningRefused` with `signing_key_missing`, `key.expired?(today)` raises it with `signing_key_expired` and the date.
- Pass `signing: override.signing` to `Approval.request` (`:153-157`).
- Summary (`:229-256`): `signing: #{key.summary(today)}` right after the `private clone:` line, then D13's line when `!policy.enabled` (`policy` from `:151`).
- `Plan.new` (`:259-265`): `signing: key`.

### Record fields — `lib/shotgun/lifecycle.rb`

`launch_fields` (`:110-131`) merges `"signing" => plan.signing.to_record` only when `plan.signing`.

### CLI — `exe/shotgun`

In `launch_command`, a new `rescue Shotgun::SigningRefused => e` placed between the `Profile::NotAllowed` rescue and the `Shotgun::Error` rescue (`:120-131`): `warn "shotgun: #{e.message}"`; `warn e.to_json_line if opts[:headless]`; `finish(events, opts[:session_id], Lifecycle.exit_record(code: EXIT_REFUSED, reason: "refused", message:).merge("refusal" => e.reason, **expires))`. This is the only `exe/shotgun` region this slice touches.

---

## Tests

- `test/shotgun/override_test.rb`: `signing = true` parses; `signing = "yes"` errors; `resolve` refuses signing without git with D18's exact message.
- `test/shotgun/approval_test.rb`: `to_record` has `"signing" => true` only when set; `lines` has `SIGNING_LINE` right after `GIT_LINE`; an approval saved without signing still matches a request without signing.
- `test/shotgun/plan_test.rb` (above `private`): with `SigningHelper.with_signing_key`, the summary has the signing line after `private clone:` and D13's line under open egress only; near-expiry adds `, in N days`; `Plan#signing` is the key; missing and expired keys raise `SigningRefused` with the right reason before any approval store write.
- `test/shotgun/lifecycle_test.rb`: `launch_fields` has `"signing"` with D16's five fields only for a signing plan, and no private key material.
- `test/shotgun/cli_signing_launch_test.rb` (new, so it cannot collide with `01`/`02`'s CLI test): dry run with a key prints the line; no key → exit 2, stderr has no `usage:`; `--headless` with an expired key → exit 2 and a parseable JSON line with `reason`, `expires`, `exit_code: 2`; `--events` file's `exit` event has `refusal`; signing without git → exit 2.

---

## Deployment

Not applicable: an opt-in `.pi-sandbox` key; repos without it see no change, and existing approvals keep matching because the record key is added only when set.
