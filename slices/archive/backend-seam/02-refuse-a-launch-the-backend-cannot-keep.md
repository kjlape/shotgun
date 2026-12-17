---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 135
axis: business rule
analogue: none (team norm not established)
pr: ~
commits: ~
---

# Slice 02 — Refuse a Launch the Backend Cannot Keep

**Depends on:** 01-choose-the-backend-on-the-host
**Parallel with:** 03, 04, 05, 06

**Job:** When a launch needs a guarantee its backend doesn't keep, or a supervisor's `--allow-backends` excludes the backend, Shotgun refuses with exit 2 before any prompt and names why, so a supervisor can tell the refusal apart. Observed via the exit event's `refusal` token (`backend_lacks_guarantee` / `backend_not_allowed`) and the pitch's message `profile compose needs a nested container engine, which backend <name> does not provide`.

**Done when:**
- `bundle exec ruby -Itest test/shotgun/backend_guarantees_test.rb` passes. It shows: `required` follows D4–D6 for every trigger. A launch with only default limits and no image keys requires neither `resource_limits` nor `image_contract`. A stub backend without `nested_engine` refuses a compose plan with exactly the pitch's message. Podman refuses nothing.
- `Plan.for(repo_with_compose_yml, [], backend: stub_without_nested_engine)` raises `Shotgun::Refused` with `refusal == "backend_lacks_guarantee"`, and no approval store is written. This is checked in a new plan-level test file.
- `exe/shotgun --allow-backends podman …` launches (dry run) as before. `--allow-backends bwrap` exits 2 as a usage error (open question 6). `Backend.restrict!(Podman, ["other"])` raises `Refused` with `refusal: "backend_not_allowed"`, and its `fields` carry `backend` and `allowed_backends`.
- The D14 gate is green and unmodified.

Implements D4, D5, D6, D16. The refusal wording, tokens and details follow open questions 5 and 6.

---

## Deliverables

### Guarantee check — `lib/shotgun/backend/guarantees.rb` (new)

Functional core: what a resolved launch needs, and the refusal.

```ruby
module Shotgun::Backend::Guarantees
  Need = Struct.new(:guarantee, :cause, keyword_init: true)   # cause: "profile compose", "git mode", ...
  # D6 (always: repo_only_writes, no_host_env, isolation), D4 (limits only when set), D5 (image keys only)
  def self.required(profile:, git:, masked:, egress:, limits_set:, image_key:, signing:) -> [Need]
  # first missing in GUARANTEES order names the message; all missing go in details
  def self.check!(backend, needs) -> nil
    # raise Shotgun::Refused.new("#{cause} needs #{NOUNS[g]}, which backend #{backend::NAME} does not provide",
    #                            refusal: "backend_lacks_guarantee",
    #                            details: {"backend" => NAME, "guarantee" => first, "missing" => all})
  NOUNS = {nested_engine: "a nested container engine", ...}  # open question 6
end
```

### Allowed backends — `lib/shotgun/backend.rb`

It appends to 01's file, after `for_session!`:

```ruby
def self.allowed(values) -> Array<String> | nil   # like Profile.allowed (profile.rb:92-111): comma lists, repeats intersect,
                                                  # unknown name → Shotgun::Error "--allow-backends: unknown backend \"x\" (expected one of: podman)",
                                                  # empty intersection → Shotgun::Error
def self.restrict!(backend, allowed) -> nil       # raise Shotgun::Refused, "backend #{NAME} is not allowed by --allow-backends #{allowed.join(",")}; not launching",
                                                  #   refusal: "backend_not_allowed", details: {"backend" => NAME, "allowed_backends" => allowed}
```

Plus `require_relative "backend/guarantees"`.

### Check before approval — `lib/shotgun/plan.rb`

One statement, inserted between `resources = …` (`:196`) and `request = …` (`:197`). Nothing else in `plan.rb`:

```ruby
Shotgun::Backend::Guarantees.check!(backend, Shotgun::Backend::Guarantees.required(
  profile: profile, git: git, masked: masks.masked.any?, egress: policy.enabled,
  limits_set: !limits.empty? || !override.limits.nil?,          # D4: a host flag or [limits]
  image_key: (override.image && "image") || (override.containerfile && "containerfile"),  # D5
  signing: override.signing))
```

### Supervisor flag — `exe/shotgun`

- `LIST_FLAGS` (`:57`): `"--allow-backends" => :allow_backends`. `FLAG_DEFAULTS` (`:58`): `allow_backends: []`.
- `launch_command`, right after 01's `fetch!` and before 01's availability check: `Shotgun::Backend.restrict!(backend, Shotgun::Backend.allowed(opts[:allow_backends]))`. A `Refused` already reaches the existing `rescue Shotgun::Refused` (`:131-138`) when the statement sits inside that `begin`, so the exit event carries the token and details.
- `LAUNCH_FLAGS`: `[--allow-backends <b,…>]`. `help`: `--allow-backends <b,…>    refuse the launch unless its backend is one of these (podman); only restricts`.

---

## Tests

- `test/shotgun/backend_guarantees_test.rb` (new): the `required` matrix covers each D6 trigger on and off. The D4 rows: no flag and no `[limits]` → not required; `--memory 2g` → required; `[limits]` only → required. The D5 rows: no key → not required; `image` → required; `containerfile` → required. `uid_remap` is required for compose and gui-compose only. `check!` with `Struct`/module stubs: names the first missing guarantee in `GUARANTEES` order, lists them all in `missing`, and produces the pitch's exact compose message. `check!(Podman, required(<everything on>))` returns nil.
- `test/shotgun/backend_refusal_plan_test.rb` (new): `Plan.for` with an injected stub backend refuses a compose fixture and a `--egress` launch before `Approval.request` (tmp `HOME`, `approvals.json` absent afterwards). With `backend: Podman`, the plan is unchanged.
- `test/shotgun/cli_allow_backends_test.rb` (new): `--allow-backends podman` and `--allow-backends=podman --allow-backends podman` dry-run the same argv as no flag. `--allow-backends bwrap`: exit 2, usage message, no record. `Backend.allowed`: intersection, empty → error. `Backend.restrict!` fields.
- **Gate (unmodified, must stay green):** `plan_test.rb` (argv and mounts for every profile: the check must not reorder anything), `cli_narrowing_flags_test.rb` and `cli_headless_test.rb` (refusal ordering and exit events), `cli_lifecycle_test.rb` (`--allow-profiles` events, `:332-347`), plus the full list in 00-overview.

---

## Deployment

Not applicable. Podman keeps all 12 guarantees, so no existing launch is refused, and `--allow-backends` is new and opt-in.
