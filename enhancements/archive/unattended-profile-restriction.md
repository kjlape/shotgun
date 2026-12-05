# Let the caller forbid profiles in unattended launches

**Status:** built 2026-12-05 · **Priority:** P3, hardening, deliberately behind the minimal integration (see [fleetd-integration-roadmap.md](../fleetd-integration-roadmap.md)) · **Where:** `lib/shotgun/plan.rb`, `lib/shotgun/profile.rb`

**Scenario:** a marker file in a repo (a `gtk` dependency, a `compose.yml`) makes detection pick `gui` or `compose` on an unattended launch, mounting the Wayland socket or enabling nested podman with seccomp unconfined and `/dev/fuse`.

**Proposal:**
- The caller can forbid profiles; at minimum `gui` and `gui-compose` (no GUI for unattended agents).
- Decide whether `compose` needs explicit opt-in for unattended launches.

**Tests:** a repo that detects `gui` fails a launch that forbids it, with the validation-refused exit code; a forbidden profile can't be reached by `.pi-sandbox` pinning either.

**Open questions:** whether `compose` is allowed in unattended launches by default. Until this ships, a supervisor should target repos without GUI markers.

**Built (2026-12-05, `cycle/unattended-app-readiness`, roadmap item D10).** Decisions:

- **An allowlist flag, not a denylist or a ceiling.** `--allow-profiles <p,…>` (any of `repo`, `compose`, `gui`, `gui-compose`) names the profiles a launch may resolve to. Profiles are not totally ordered (`compose` and `gui` each grant something the other lacks), so a `--max-profile` would have needed an order that doesn't exist; and an allowlist fails closed when a profile is added later. A supervisor that wants "no GUI" passes `--allow-profiles repo,compose`; an unattended app's runner passes `--allow-profiles repo`.
- **Only restricts.** Repeating the flag intersects the sets, so a wrapper that adds its own restriction can never undo its caller's; an empty intersection, an unknown name or an empty entry is a usage refusal. Nothing about the flag can widen a launch: it is a check after resolution, not an input to it.
- **Checked on the resolved profile, right after resolution.** Detection and a `.pi-sandbox` `profile` pin are both covered (the agent can't escape the restriction by pinning), and the check runs before the approval request, the profile-change prompt, the image build, the record and podman, so a refused launch leaves nothing behind (no record, no id taken). A pin to an allowed, narrower profile is fine.
- **Refusal is exit 2 with a reason a supervisor can match.** stderr says `profile compose (detected from compose.yml) is not allowed by --allow-profiles repo; not launching` (or `(.pi-sandbox pins it)`). The `--events` stream gets only the `exit` event: `reason: "refused"` plus `refusal: "profile_not_allowed"`, `profile` and `allowed_profiles`. An allowed launch shows `allowed profiles: …` in the summary and `allowed_profiles` in the `launch` event and the record (null without the flag).
- **No default restriction for `--headless`.** Headless launches keep resolving any profile, as before; forbidding `compose` by default would break existing unattended compose users silently, and the restriction is one flag away. docs/profiles.md recommends `--headless --allow-profiles repo` for unattended agents.
- **Host-side and headless-compatible.** Like `--egress` and `--agent`, it is the host's own choice and needs no approval; the sandbox has no way to pass or change it.

**Tests:** `profile_test.rb` (parsing, intersection, refusal message), `plan_test.rb` (a detected `compose`, a pinned `compose` and a `gui` refused; an allowed profile passes with its summary line), `cli_lifecycle_test.rb` (exit 2 before podman runs, no record, the exit event's `refusal`/`profile`/`allowed_profiles`; a second flag can't widen; the `launch` event carries the set; unknown names refused) and `lifecycle_integration_test.rb` (real podman: a refused compose launch creates no container).
