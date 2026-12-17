# Unicode bidi and format characters in branch names or subjects can spoof delivery and clean rows

**Severity:** minor · **Where:** `lib/shotgun/deliver.rb:579` (`Deliver.printable`), `lib/shotgun/clean.rb:429` (`branches_note`)
**Estimated effort:** dollar
**Estimated value:** dollar

`printable` replaces only `[[:cntrl:]]`. Characters such as U+202E (right-to-left override), U+2066 to U+2069 isolates, U+200B zero-width space and U+FEFF are format characters (`Cf`), not control characters, so they pass through. An agent can name a branch or write a commit subject that, in a terminal, reorders or hides text so that an `also kept:` row, an `other branches:` note or a review row looks like a different branch or a clean signature line.

**Repro:** in a session, `git branch "$(printf 'x\xe2\x80\xaeevil')"`, then `shotgun deliver`. Not run; confirmed by reading the code.

**Impact:** display spoofing only: the refs created are exact and nothing executes. The commit subject path predates this cycle; the cycle added branch names to the same surface.

**Fix direction:** also replace `\p{Cf}` (and optionally `\p{Zl}`/`\p{Zp}`) in `printable` and in the copy in `Clean.branches_note`; share one helper. Add a test with U+202E.
