---
status: completed
completed: 2026-10-14
audited: 2026-09-28
wave: 4
---

# Slice 05 — docs, integration matrix, and final acceptance

**Depends on:** 02-build-from-containerfile + 03-approval-and-reprompt + 04-scaffold-containerfile
**Parallel with:** none

**Done when:** the full matrix (default / image / containerfile first-run / re-run / changed-run) passes under `SHOTGUN_INTEGRATION=1` against real podman, docs state the new behavior, and `bundle exec rake` is fully green including the docs-wording tests.

---

## Deliverables

### Docs — `docs/ARCHITECTURE.md`, `docs/profiles.md`

Add the `.pi-sandbox` `image`/`containerfile` keys where profile/paths are documented: what each grants, the mutual exclusion, the containerfile approval-and-reprompt flow, and the image contract the built image must satisfy. Keep `docs/profiles.md` wording compatible with `test/shotgun/profiles_doc_test.rb` (extend that test if wording must change). State explicitly what this cycle does **not** do (no publishing, no digest pinning, no caching policy) so the No Gos stay visible to the next cycle.

### CLI wiring sweep — `exe/shotgun`

Confirm the full ordering in one place and that every path composes: `Override.load` → `Plan.for` (request includes containerfile digests) → `Approval.check` → `Images.ensure_pulled`/`Images.build` → exec argv. Fix nothing here unless a seam from waves 1–3 doesn't compose; report any fix as a deviation.

### Integration tests — `test/shotgun/` (new `cli_image_integration_test.rb`)

Marked `SHOTGUN_INTEGRATION=1`, following `run_integration_test.rb` conventions:

- repo with `image = "localhost/shotgun-agent:latest"` (already local): launches, no pull attempted
- repo with a scaffolded Containerfile: first launch prompts, approve → image builds → container runs `whoami` as dev (uid 65535)
- second launch: silent build-check, launches
- append an instruction, launch again: re-prompt shows the `+` line; approve → rebuild → launch

---

## Tests

- The integration matrix above (each bullet one test)
- `profiles_doc_test.rb` still passes (or is extended alongside the doc edit)
- Full `bundle exec rake` green with all prior slices' tests
- CLI: `shotgun --help` mentions `scaffold`
