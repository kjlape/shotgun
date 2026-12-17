---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 180
axis: workflow step
analogue: none (team norm not established)
pr: ~
commits: [60ad507]
---

# Slice 04 — Hand the key to a session as a Podman secret

**Wave:** 2
**Depends on:** 01-create-and-show-the-agent-signing-key
**Parallel with:** 02, 03, 05, 06
**Decisions:** D1 (and D2's "store is the source of truth")

**Job:** When a session is handed the agent key, it appears inside the sandbox as a 0400 file owned by `dev` at `/run/secrets/shotgun-signing-<id>`. The key never touches argv, env, a host path, `/workspace`, `/home/dev` or the `.pi` volume, and no copy outlives the session, whether it ends normally, is stopped after its launcher was SIGKILLed, or is left for `shotgun clean`. Observed via an integration test that reads the file inside a container and then `podman secret ls`, and via `shotgun clean`'s listing.

**Done when:**
- `KeyTransport` is an interface (documented duck type) with exactly one implementation, `KeyTransport::PodmanSecret`, and `KeyTransport::DEFAULT = PodmanSecret`.
- `PodmanSecret.args(id)` → `["--secret", "shotgun-signing-<id>,type=mount,target=/run/secrets/shotgun-signing-<id>,uid=65535,gid=65535,mode=0400"]` and `key_path(id)` → `/run/secrets/shotgun-signing-<id>`. Both are pure, so planning can name them without podman.
- `PodmanSecret.prepare(id, key_path, podman:)` runs `podman secret create --label shotgun.session=<id> shotgun-signing-<id> -` with the private key bytes on **stdin only**. `teardown(id, podman:)` runs `podman secret rm` and ignores "no such secret".
- `KeyTransport.with_session(transport, id, key_path) { … }` prepares, yields, and tears down in an `ensure`.
- `RepoLaunch` has a `key_args` field; `Launch.podman_args` emits it right after `Agent.args` (`launch.rb:81`), so every profile argv carries it. `nil` → nothing, and existing argv is byte-identical.
- `shotgun stop <id>` with the launcher gone tears the session's secret down (`cleanup_session`, idempotent, no record key needed).
- `shotgun clean` plans a `signing_secret` action for every ended session whose `shotgun-signing-<id>` secret exists (never for a `running`/`starting`/`unknown` one). `--everywhere` also plans orphans: `shotgun-signing-*` secrets whose id has no session record. Both are found with one `podman secret ls --filter name=shotgun-signing- --format {{.Name}}` (label filters are unsupported on podman 6.1.4). `--json` lists the new kind.
- `SHOTGUN_INTEGRATION=1`: `key_transport_integration_test.rb` prepares a secret from a `SigningHelper` key, runs `localhost/shotgun-agent:latest` with `Launch::KEEP_ID` and `args(id)`, and reads back the key's first line and its `-r-------- dev dev` mode. After `with_session` returns, or after `clean` runs, `podman secret ls` has no `shotgun-signing-<id>`.
- `bundle exec rake` passes.

`Plan.for` does not set `key_args` and `run_session` does not call `with_session` yet: `07` does both, once `03`'s `Plan#signing` exists.

---

## Deliverables

### Interface — `lib/shotgun/key_transport.rb` (new)

```ruby
# How the agent signing key reaches a session. One implementation per container backend; Plan, the CLI
# and Clean use only this interface. A transport's copy is transient: Signing's store is the source of truth.
# Contract (module functions on the implementation):
#   key_path(id)               -> String         in-container path of the private key (pure)
#   args(id)                   -> Array<String>  run flags that expose it at key_path (pure; planning)
#   prepare(id, key_path, podman:) -> void       create the transient copy from the host key file
#   teardown(id, podman:)      -> void           remove it; idempotent, best effort
#   list(podman:)              -> Hash{id => handle}  every copy this transport has (for clean); {} when the backend can't be asked
#   remove(handle, podman:)    -> void           raises Shotgun::Error on failure (clean reports it)
module Shotgun::KeyTransport
  DEFAULT = PodmanSecret
  def self.with_session(transport, id, key_path, podman: …) { yield } # prepare; yield; ensure teardown
end
```

### Podman backend — `lib/shotgun/key_transport/podman_secret.rb` (new)

`PREFIX = "shotgun-signing-"`, `LABEL = Session::LABEL`, `name(id)`, and the contract above. `prepare` reads the key with `File.binread` and sends it through `Open3.capture3(…, stdin_data:)`; it never builds argv or env from key bytes. `list` parses `podman secret ls` names back to ids. Doc comments say why: no filter by label on podman 6.1.4; the file driver keeps a 0600 copy under `~/.local/share/containers` (protected) only while the secret exists.

### Require — `lib/shotgun.rb`

`require_relative "shotgun/key_transport"` right after `require_relative "shotgun/egress"` (`key_transport.rb` requires its backend).

### Argv — `lib/shotgun/launch.rb`

`RepoLaunch` (`:25-27`) gains `:key_args` (comment: the transport's run flags for the agent key; nil without signing); `podman_args` adds `*(launch.key_args || [])` after `Agent.args` (`:81`).

### Cleanup — `lib/shotgun/clean.rb`

New kind `"signing_secret"` in the `Action` comment, `ORDER` (`:61`, after `"egress"`) and `NOUNS` ("signing key copy"); `session_plan` (`:90-118`) takes `secret_exists:` (id → handle or nil) and adds the action for non-held sessions; `plan` passes it through; a new `orphan_secrets(handles, known)` beside `orphan_state_dirs` (`:136`); `perform` (`:250`) calls `KeyTransport::DEFAULT.remove`.

### CLI — `exe/shotgun`

- `cleanup_session` (`:897-908`): `KeyTransport::DEFAULT.teardown(record["id"])` before the egress lines, rescuing `Shotgun::Error`.
- `clean_plan` (`:650-689`): one `KeyTransport::DEFAULT.list` call, its lookup passed as `secret_exists:`.
- `clean_everywhere` (`:695-716`): `Clean.orphan_secrets(list, known)`.

No other `exe/shotgun` region.

---

## Tests

- `test/shotgun/key_transport_test.rb` (new): `args`/`key_path`/`name` exact strings; `prepare` with a fake `podman:` gets the key bytes on stdin and none in argv or env; `teardown` swallows "no such secret"; `with_session` tears down when the block raises; `list` maps names to ids and ignores other secrets.
- `test/shotgun/launch_test.rb`: `key_args` lands after the agent flags and before `-w`; nil changes nothing.
- `test/shotgun/clean_test.rb`: an ended session with a secret plans `signing_secret`; a running or starting one is kept; an orphan is planned under `--everywhere` only; `ORDER` puts it before `record`.
- `test/shotgun/cli_clean_test.rb` (or the existing stop test file): with a fake podman on PATH (the existing CLI test pattern), `clean --dry-run --json` lists the `signing_secret` action.
- `test/shotgun/key_transport_integration_test.rb` (new, `SHOTGUN_INTEGRATION=1`): the real round trip above. It removes only its own `shotgun-signing-<test id>` secret in teardown.

---

## Deployment

Not applicable on its own: nothing calls `prepare` until `07`. Rollback is a revert; any `shotgun-signing-*` secret left behind by a test can be removed with `podman secret rm`.
