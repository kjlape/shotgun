---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 195
axis: none
analogue: none (team norm not established)
pr: ~
commits: [db53a81]
---

# Slice 01 — Create and show the agent signing key

**Wave:** 1
**Depends on:** none
**Parallel with:** none
**Decisions:** D2, D3, D4, D5, D7, D10 (status half)

**Job:** When the user runs `shotgun signing create --name "Kaleb's agent" --email agent+shotgun@example.com`, Shotgun makes an ed25519 key in its own store and prints the public half to register on the forge; `shotgun signing status` then shows the fingerprint, identity, dates and store path (exit 0), or that there is no usable key (exit 1). Observed via the command output and the files under `~/.local/share/shotgun/signing/`.

**Done when:**
- `exe/shotgun signing create --name N --email E [--expires 30d|4w|YYYY-MM-DD]` under a tmp `HOME` creates `~/.local/share/shotgun/signing/` (0700) holding `agent_ed25519` (0600, OpenSSH, no passphrase), `agent_ed25519.pub`, and `key.json` (`fingerprint`, `public_key`, `name`, `email`, `created`, `expires`), and prints the pitch's block: fingerprint, identity, expiry with "(Shotgun stops using it after this date)", the no-passphrase note, and the `ssh-ed25519 …` line to register as a *signing* key. Exit 0.
- Missing `--name` or `--email` → exit 2, nothing written. `--expires` defaults to 30 days and accepts `Nd`, `Nw` or `YYYY-MM-DD`, with no cap and no `never`; anything else → exit 2. (A past date waits on open question 1.)
- If `--email` equals the host git `user.email`, create warns on stderr and still creates the key. (Which config is read waits on open question 5.)
- A second `create` while a key exists → exit 2, naming the existing fingerprint and expiry and telling the user to run `shotgun signing remove` first (D5).
- No `ssh-keygen` on PATH → exit 2 with an install hint (D3), nothing written.
- A symlinked store dir is refused (exit 2) by both `create` and `status`.
- `exe/shotgun signing status` prints fingerprint, identity, created, `expires: <date> (N days left)` (with `, in N days`-style near-expiry wording when ≤7 days, D10) or `(expired)`, and the store path. Exit 0 for a usable key; exit 1 when the key is missing or expired. There is no `--json`.
- `Paths.validate_repo` and `.pi-sandbox` `paths` refuse `~/.local/share/shotgun` and its ancestors.
- `bundle exec rake` passes.

---

## Deliverables

### Key store — `lib/shotgun/signing.rb` (new)

Imperative shell over host files and `ssh-keygen`, with a pure `Key` value. Owned by this slice; `02` appends `Signing.remove` after `create`.

```ruby
module Shotgun::Signing
  DIR = File.join(".local", "share", "shotgun", "signing") # under $HOME (Paths.home, never XDG); Paths::PROTECTED_DIRS
  KEY = "agent_ed25519"; META = "key.json"
  DEFAULT_EXPIRES = "30d"; NEAR_EXPIRY_DAYS = 7

  Key = Struct.new(:fingerprint, :public_key, :name, :email, :created, :expires, keyword_init: true) do
    def expires_on = Date.iso8601(expires)
    def expired?(today) = today > expires_on          # usable through the displayed date (D4)
    def days_left(today) = (expires_on - today).to_i
    def near_expiry?(today) = !expired?(today) && days_left(today) <= NEAR_EXPIRY_DAYS
    # "agent key SHA256:… as Name <email>, expires 2027-01-04[, in N days]" — the launch summary's tail (03) and status share it
    def summary(today) -> String
    # D16's record shape; never the private key
    def to_record = {"fingerprint", "public_key", "name", "email", "expires"}
  end

  class Exists < Shotgun::Error; attr_reader :key; end   # D5

  def self.dir(home = Shotgun::Paths.home) -> String
  def self.private_key_path(home = Shotgun::Paths.home) -> String   # read by 04's transport only
  def self.load(home: Shotgun::Paths.home) -> Key | nil
    # nil when key.json or the key file is absent; Shotgun::Error on a symlinked dir or a malformed key.json
  def self.parse_expires(text, today:) -> Date
    # "Nd" | "Nw" | "YYYY-MM-DD"; Shotgun::Error otherwise
  def self.create(name:, email:, expires:, today:, home: Shotgun::Paths.home, keygen: "ssh-keygen") -> Key
    # raises Exists when load returns a key; Shotgun::Error with an install hint when keygen is not runnable
    # mkdir -p 0700, refuse a symlinked dir; `ssh-keygen -q -t ed25519 -N "" -C <email> -f <tmpdir in store>/agent_ed25519`;
    # fingerprint from `ssh-keygen -lf <pub>`; rename into place; key.json written atomically (tmp + rename, 0600, like Approval.write_store approval.rb:324-329)
end
```

### Protected store — `lib/shotgun/paths.rb`

Add `.local/share/shotgun` to `PROTECTED_DIRS` (`:67-75`) and extend the comment above it to name the agent signing key.

### Require — `lib/shotgun.rb`

`require_relative "shotgun/signing"` on the line right after `require_relative "shotgun/approval"`. (`04` adds its require after `"shotgun/egress"`, so the two don't touch.)

### CLI — `exe/shotgun`

- `dispatch` (`:10-26`): `when "signing" then signing(argv)`.
- New methods right after `scaffold` (before `deliver`): `signing(argv)` (case on `create`/`status`, else usage error), `signing_create(argv)` (parses `--name`, `--email`, `--expires`, also in `--flag=value` form; warns on a host-email match; prints the block), `signing_status(argv)` (prints the fields; returns 0 or 1). `--yolo` is dropped as in `deliver`/`clean`.
- `USAGE` (`:934-938`): add `shotgun signing create --name <n> --email <e> [--expires <when>] | shotgun signing status`. `help` (`:946-961`): one line for `signing create|status`.

### Test fixture — `test/signing_helper.rb` (new)

`SigningHelper.with_signing_key(home, expires: (Date.today + 30).iso8601, name:, email:)` creates a real store through `Signing.create` under a tmp `HOME` (skips when `ssh-keygen` is missing), plus `write_expired_key(home)`, which rewrites `key.json`'s `expires` to yesterday. `03`, `04`, `05` and `07` require it read-only (D19).

---

## Tests

- `test/shotgun/signing_test.rb` (new): `parse_expires` for `7d`, `2w`, `2027-01-04`, bad input; `Key#expired?` is false on the expiry date and true the day after; `days_left`/`near_expiry?`/`summary` (with and without `, in N days`); `create` writes the three files with modes 0700/0600, a `key.json` with D2's fields, and a fingerprint equal to `ssh-keygen -lf`; `create` again raises `Exists`; `create` with `keygen: "/nonexistent"` raises with the install hint and leaves no dir; `load` refuses a symlinked dir and returns nil for an empty `HOME`.
- `test/shotgun/paths_test.rb`: `~/.local/share/shotgun` and `~/.local/share/shotgun/signing` are refused as `.pi-sandbox` paths; `~/.local/share` is refused as an ancestor.
- `test/shotgun/cli_signing_test.rb` (new): acceptance through `exe/shotgun` with a tmp `HOME`: create prints the block and exits 0; missing `--name` exits 2; a second create exits 2 naming the fingerprint and `shotgun signing remove`; the email-match warning (once open question 5 is answered); `status` exits 0 with fields, 1 with no key, 1 with an expired key (`write_expired_key`).

---

## Deployment

Not applicable: a new subcommand and a new store; nothing existing changes. Rollback is reverting the commit; a created store under `~/.local/share/shotgun/signing/` stays on disk and is inert without the rest of the cycle.
