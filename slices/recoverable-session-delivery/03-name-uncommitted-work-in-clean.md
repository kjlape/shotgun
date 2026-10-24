---
status: completed
completed: 2026-10-23
audited: 2026-10-23
wave: 2
---

# Slice 03 — Name Uncommitted Work In Clean

**Depends on:** 01-hold-back-dirty-sessions
**Parallel with:** 02-safe-peek-hint

**Done when:** `shotgun clean --all` listing and confirm text say that discarding an undelivered session loses any uncommitted work in it, `clean` without `--all` still never removes an undelivered session, `--all` still needs the existing y/N on a terminal, and `bundle exec rake` passes.

---

## Deliverables

### Wording — `lib/shotgun/clean.rb`

Pure change to the undelivered section heading in `Clean.listing` (`clean.rb:81`) and the `Clean.confirm` question text (`clean.rb:134-139`): name uncommitted work (and commits not yet delivered) as what discarding loses when undelivered sessions are among the candidates. No new flag and no stronger confirmation.

### Docs — `docs/profiles.md`

One sentence that discarding a held-back session loses its uncommitted work and needs `clean --all`.

---

## Tests

- Unit (`test/shotgun/clean_test.rb`): the listing's undelivered section names uncommitted work; `confirm` still accepts only y/yes and asks only on a tty.
- Error path: `candidates(buckets, all: false)` still excludes undelivered.
- CLI/acceptance (`test/shotgun/cli_clean_test.rb`): `clean --all` on an undelivered session prints the new warning; without a tty nothing is deleted (exit 2).

---

## Deployment

Not applicable — wording only; revert the commit to roll back.
