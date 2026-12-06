# Deliver's `signatures not checked` does not say why

**Severity:** low · **Where:** `lib/shotgun/deliver.rb:392-423` (`Deliver.signatures`), `lib/shotgun/deliver.rb:435-437` (`signature_label`)

`signatures` returns a bare `:unchecked` for several causes: the session record's key or fingerprint is not a string, `ssh-keygen` is not runnable, the key contains control characters, `git log` exits non-zero (its stderr is discarded), or a `SystemCallError`/`IOError`. The user only sees `signatures not checked`. The cause is neither printed nor stored in the delivered record, so a signing session that could not be verified is indistinguishable from other `:unchecked` causes.

**Repro:** deliver a signing session on a host without `ssh-keygen` on PATH, or with a record whose `signing.public_key` was edited. Each prints the same label.

**Impact:** low. The verdict is advisory and the delivery proceeds, as D14 requires. The cost is diagnosis time. The adversary reviewer also noted the agent controls the commit objects `git log` walks, so input that makes it exit non-zero turns a `none signed by agent key` result into the neutral `signatures not checked`. The auditor challenged the warning rating (no verdict is computed wrongly, D14 is followed) and put it at info at most.

**Fix direction:** the user chose not to fix this in the agent commit signing cycle (disputed review finding); the human decides later. If taken up: return `[:unchecked, reason]`, print the reason once per deliver on stderr, and optionally record `"signatures" => "unchecked"`.
