---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 90
axis: workflow step
analogue: none (team norm not established)
pr: ~
commits: [7dc87d4]
---

# Slice 05 — Report signatures on delivery

**Wave:** 2
**Depends on:** 01-create-and-show-the-agent-signing-key (test fixture only)
**Parallel with:** 02, 03, 04, 06
**Decisions:** D14, D15

**Job:** When the user runs `shotgun deliver` on a session that ran with signing, each branch line says what actually arrived: `3 commits, all signed by agent key`, `2 commits, 1 unsigned`, `4 commits, 1 unsigned, 1 not signed by agent key`, and so on. Unsigned work still lands. Observed via `shotgun deliver`'s output.

**Done when:**
- For an item whose record has a `"signing"` hash (D16 shape: `fingerprint`, `public_key`, …), `Deliver.prepare` sets `item.signatures` to `{agent:, unsigned:, other:}` from `git -c gpg.ssh.allowedSignersFile=<tmp 0600> -c gpg.ssh.program=ssh-keygen log --format=%H%x09%G?%x09%GF <base>..<sha>` run in the **host repo** on the already-fetched objects. The allowed-signers file is built from the **record's** public key (`* <public_key>`, no `valid-before`), so a later rotation or removal does not change the verdict. Categories: `agent` = `G` with `%GF` equal to the record's fingerprint; `unsigned` = `N`; `other` = everything else.
- Records without `"signing"` get no verdict: their lines are byte-identical to today's.
- When the host can't verify (no `ssh-keygen` on PATH, or that `git log` fails), the line reads `N commits, signatures not checked`, and the session still delivers with the same exit status. Signature checking never holds back or fails a delivery.
- `Deliver.line` and `width` use the full label, so columns still line up. D15's shown forms are exact: `3 commits, all signed by agent key` · `1 commit, signed by agent key` · `2 commits, 1 unsigned` · `2 commits, none signed` · `4 commits, 1 unsigned, 1 not signed by agent key`. Mixed counts follow the last form, leaving out zero parts. The forms D15 doesn't show wait on **open question 3**.
- Optional (D15, cut first if over budget): the delivered record carries `"signatures" => {"agent", "unsigned", "other"}`.
- `bundle exec rake` passes.

---

## Deliverables

### Verdict and wording — `lib/shotgun/deliver.rb`

```ruby
Item = Struct.new(:record, :clone, :tmp_ref, :sha, :commits, :subject, :signatures, keyword_init: true)  # :29-31

# @param signing [Hash] the record's "signing"  @return [Hash{Symbol=>Integer}, :unchecked]
def self.signatures(repo_dir, base, sha, signing, keygen: "ssh-keygen") -> {agent:, unsigned:, other:} | :unchecked
  # Tempfile (0600, Dir.tmpdir, never the repo) with "* <public_key>"; one git log; parse "%H\t%G?\t%GF"
# @return [String] "3 commits" | "3 commits, all signed by agent key" | … (pure)
def self.signature_label(commits, signatures) -> String
# optional D15 record: Session.mark_delivered(record) plus "signatures" when the item has a Hash verdict
def self.delivered_record(item) -> Hash
```

`prepare` (`:138-186`) computes `signatures` for an item only when `record["signing"].is_a?(Hash)`, after `commits` is known and nonzero. `line`/`width` (`:352-361`) call `signature_label(item.commits, item.signatures)` instead of `commit_label`. Update the class doc comment: verification reads only objects already in the host repo, like counting and subjects.

### CLI — `exe/shotgun` (only if the optional record is kept)

`deliver_repo` (`:559`): `Session.write(dir, Deliver.delivered_record(item))` instead of `Session.mark_delivered(item.record)`. `lib/shotgun/session.rb` is not touched (`06` owns it).

---

## Tests

- `test/shotgun/deliver_test.rb` (append):
  - `signature_label`: every D15 form exactly, plus nil → today's `commit_label` and `:unchecked` → `, signatures not checked`.
  - `signatures` on a real temp repo with `SigningHelper` keys: commits signed by the record's key → agent; an unsigned commit → unsigned; a commit signed by a second key → other; a verdict from a record whose key has since been removed from the store is still agent; `keygen: "/nonexistent"` → `:unchecked`.
  - Host config can't sway it: with `GIT_CONFIG_GLOBAL` naming another `gpg.ssh.allowedSignersFile`, the record's key still decides.
- `test/shotgun/cli_deliver_test.rb` (append): delivering a fixture session whose record has `"signing"` prints `1 commit, signed by agent key`; a record without it prints `1 commit` unchanged; the exit status is unchanged when verification is unavailable.

---

## Deployment

Not applicable: output wording only for records that carry `"signing"`, which only signing launches (`03`) write.
