---
status: completed
completed: 2026-12-05
audited: ~
est_loc: 30
axis: workflow step
analogue: none (team norm not established)
pr: ~
commits: [e804cc0]
---

# Slice 06 — Sign commits in the session clone

**Wave:** 2
**Depends on:** 01-create-and-show-the-agent-signing-key (test fixture only)
**Parallel with:** 02, 03, 04, 05
**Decisions:** D11, D12

**Job:** When a git-mode session's clone is set up for signing, every commit the agent makes is SSH-signed by default, with author and committer set to the agent identity. On an image without `ssh-keygen`, the session stops at once with a clear message instead of failing on the first commit. Observed via an integration test that commits through the setup script and inspects the commit object, and via the script's exit status on an image without `ssh-keygen`.

**Done when:**
- `Session.setup_command(id:, base:, name:, email:, command:, signing: nil)` is unchanged byte-for-byte when `signing` is nil.
- With `signing: {key_path: "/run/secrets/shotgun-signing-<id>"}`, the script first checks `command -v ssh-keygen` and, without it, prints `shotgun: signing = true needs ssh-keygen in the image; rebuild the default image from container/ or install openssh-keygen in yours (docs/profiles.md, The image contract)` to stderr and exits 127, before cloning (D12; same shape as `Agent.wrapper`, `agent.rb:142-152`). After the existing `user.name`/`user.email` lines (which carry the agent identity: the caller passes it, D11), it runs `git config gpg.format ssh`, `git config user.signingkey <key_path>`, `git config commit.gpgsign true` and `git config tag.gpgsign true`, all values Shellwords-escaped.
- `container/Containerfile` (`:6-10`) and `Scaffold::TEMPLATE`'s apk list (`scaffold.rb:105-107`) both install `openssh-keygen`.
- After `podman build -t localhost/shotgun-agent:latest container/`, `SHOTGUN_INTEGRATION=1 … signing_clone_integration_test.rb` runs the setup script with a test key mounted at a test-only path and a commit command. The new commit's `git cat-file -p HEAD` has a `gpgsig -----BEGIN SSH SIGNATURE-----` header, and author and committer are the agent identity. The test-only bind mount is not product code.
- `bundle exec rake` passes.

---

## Deliverables

### Setup script — `lib/shotgun/session.rb`

`setup_command` (`:382-394`) gains `signing:` (a Hash with `:key_path`, or nil): it prepends the `ssh-keygen` check and appends the four `git config` lines. Update the doc comment (`:370-381`): when signing, `name`/`email` are the agent identity from the key, not the host's, and `key_path` is the transport's in-container path. The only caller (`plan.rb:174`) is updated by `07`; the default `signing: nil` keeps it working until then.

### Default image — `container/Containerfile`

Add `openssh-keygen` to the `apk add` list (`:6-10`) with a short comment: git signs SSH commits through `ssh-keygen -Y sign`.

### Scaffold — `lib/shotgun/scaffold.rb`

Add `openssh-keygen` to `TEMPLATE`'s apk list (`:105-107`) so scaffolded images keep signing working.

---

## Tests

- `test/shotgun/session_test.rb`: nil `signing` → identical script; with signing, the check comes before `git clone`, the four config lines follow `user.email`, and a key path with a space is escaped.
- `test/shotgun/scaffold_test.rb`: the template's apk list includes `openssh-keygen`, like the default `Containerfile` (beside the existing parity check at `:41-49`).
- `test/shotgun/signing_clone_integration_test.rb` (new, `SHOTGUN_INTEGRATION=1`, needs the rebuilt image): a signed commit as described above; and on `docker.io/library/alpine` without `openssh-keygen` (or with `ssh-keygen` removed from PATH), the script exits 127 with the message.

---

## Deployment

- **Order / rollout:** rebuild the default image after this merges (`podman build -t localhost/shotgun-agent:latest container/`); `docs/WORKFLOW.md` already says to rebuild after any change under `container/`. Repos with a `containerfile` rebuild on their next approved build; their own Containerfiles need `openssh-keygen` added by hand (documented by `07`).
- **Data:** none.
- **Rollback:** revert; the extra apk package is harmless in an older image.
- **Post-deploy verification:** `podman run --rm localhost/shotgun-agent:latest sh -c 'command -v ssh-keygen'` prints a path.
