# Ask when the detected profile changes since the last launch

**Priority:** minor · **Where:** `lib/shotgun/approval.rb` (`Approval.request`)

The approval prompt only covers what `.pi-sandbox` requests. A repo with no request follows detection silently, and detection reads files in the writable `/workspace`.

**Scenario:** from inside a `repo`-profile sandbox, the agent adds a `compose.yml`. The next `shotgun <repo>` detects `compose` and launches with seccomp=unconfined, `unmask=all`, `/dev/fuse` and `/dev/net/tun`, without asking. A GUI marker (e.g. a `gtk` dependency in `Cargo.toml`) does the same for `gui` and the Wayland socket.

**Proposal:** record the profile each repo last launched with, in the approval store (`~/.config/shotgun/approvals.json`). When the resolved profile differs from the recorded one, show the change (`repo → compose`, and the file that triggered it) and prompt as for a `.pi-sandbox` request. With no TTY, refuse, and let `--yolo` approve without asking, as `Approval.check` already does.

**Open questions:**
- Should the first launch of an unseen repo record its profile silently, or ask? Recording silently keeps the common case quiet.
- Should only a change to a wider profile prompt (`repo` → `compose`/`gui`/`gui-compose`), or any change?
