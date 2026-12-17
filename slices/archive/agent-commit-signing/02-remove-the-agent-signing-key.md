---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 55
axis: operation
analogue: none (team norm not established)
pr: ~
commits: [13e5cbd]
---

# Slice 02 — Remove the agent signing key

**Wave:** 2
**Depends on:** 01-create-and-show-the-agent-signing-key
**Parallel with:** 03, 04, 05, 06
**Decisions:** D5 (rotation = remove, then create), D6

**Job:** When the user wants to retire or rotate the agent key, `shotgun signing remove` deletes it from Shotgun's store after a y/N on a terminal (or `--yes`), and tells them to remove it from the forge too. Observed via the command output and the store directory being gone.

**Done when:**
- On a TTY, `exe/shotgun signing remove` asks `Remove agent signing key SHA256:…? [y/N]` on stderr. `y` removes the key, the `.pub` and `key.json` (and the store dir when empty), then prints the fingerprint, says to remove the key from the forge too, and notes that running sessions keep their copy until they end. Exit 0. Anything else keeps the key, exit 0, like `Clean.confirm`'s decline.
- `--yes` removes without asking.
- No TTY and no `--yes` → exit 2, nothing removed ("no terminal to confirm on (pass --yes)"), like `clean` (`exe/shotgun:744-750`).
- After a remove, `signing create` succeeds again (rotation, D5).
- No key at all → behavior waits on **open question 2**; do not implement that branch before the answer.
- `bundle exec rake` passes.

---

## Deliverables

### Removal — `lib/shotgun/signing.rb` (append after `Signing.create`)

```ruby
# Deletes the store's key files and the dir when empty; refuses a symlinked dir (like load).
# @return [Key] what was removed  @raise [Shotgun::Error] when there is no key (wording per open question 2)
def self.remove(home: Shotgun::Paths.home) -> Key
```

### CLI — `exe/shotgun`

- Inside `signing` (from 01): `when "remove" then signing_remove(argv)`.
- New method `signing_remove(argv)` placed right after `signing_status`: parses `--yes`; asks through a y/N helper modeled on `Clean.confirm` (`clean.rb:409-418`: ask only when `$stdin.tty?`, question to stderr); prints D6's three facts.
- `USAGE` and `help`: add `| shotgun signing remove [--yes]`. (No other wave-2 slice edits `USAGE`/`help`.)

---

## Tests

- `test/shotgun/signing_test.rb` (append): `remove` deletes the three files and the empty dir and returns the key; refuses a symlinked dir.
- `test/shotgun/cli_signing_test.rb` (append): `remove --yes` exits 0, the output names the fingerprint, "forge" and "running sessions", and `status` then exits 1; `remove` without a TTY or `--yes` exits 2 and keeps the files; create → remove --yes → create succeeds. The no-key case is added once open question 2 is answered.

---

## Deployment

Not applicable: a new subcommand that touches only Shotgun's own store.
