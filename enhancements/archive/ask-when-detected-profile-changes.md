# Ask when the detected profile changes since the last launch

**Priority:** minor · **Where:** `lib/shotgun/approval.rb` (`Approval.request`)

The approval prompt only covers what `.pi-sandbox` requests. A repo with no request follows detection silently, and detection reads files in the writable `/workspace`.

**Scenario:** from inside a `repo`-profile sandbox, the agent adds a `compose.yml`. The next `shotgun <repo>` detects `compose` and launches with seccomp=unconfined, `unmask=all`, `/dev/fuse` and `/dev/net/tun`, without asking. A GUI marker (e.g. a `gtk` dependency in `Cargo.toml`) does the same for `gui` and the Wayland socket.

**Proposal:** record the profile each repo last launched with, in the approval store (`~/.config/shotgun/approvals.json`). When the resolved profile differs from the recorded one, show the change (`repo → compose`, and the file that triggered it) and prompt as for a `.pi-sandbox` request. With no TTY, refuse, and let `--yolo` approve without asking, as `Approval.check` already does.

**Open questions:**
- Should the first launch of an unseen repo record its profile silently, or ask? Recording silently keeps the common case quiet.
- Should only a change to a wider profile prompt (`repo` → `compose`/`gui`/`gui-compose`), or any change?

## Decision

Implemented in `a933af3`, with `5027a09` running the test suite under a throwaway `HOME` so tests can't write to the real approval store.

- The first launch of a repo, a launch with the same profile, and a narrowing change are all recorded silently. A widening change prompts. `compose` and `gui` count as wider than each other, since each grants something the other lacks. `Profile::GRANTS` is the one place that defines this.
- The prompt shows `from → to` and the repo files behind the gained grants.
- With no TTY, shotgun refuses. `--yolo` approves without asking and records nothing.
- A widening alongside an unapproved `.pi-sandbox` request is folded into that one prompt.
- Storage: a `launched_profile` key inside each repo's entry in the approval store. Old entries fall back to their approved `profile`.

Open: whether `--yolo` should record the profile it launched with (it currently doesn't), and the "detected from" line listing markers even when a pin did the widening.
