# agent-commit-signing — decisions made by the user (2026-12-05)

Pitch: pitches/archive/agent-commit-signing.md (SSH signing key, as pitched; no GPG). Pitch review (stress-test-pitch) explicitly SKIPPED: user approves the bet.

| # | Decision |
|---|---|
| D1 | Key transport into the container is an ABSTRACTION: a small transport interface (e.g. prepare per session / argv for launch / teardown / sweep) so each future container backend implements its own method. First and only implementation: per-session Podman secret (`podman secret create` from stdin, labeled with the session id), mounted `type=mount,target=/run/secrets/<name>,uid=65535,gid=65535,mode=0400`; removed in an ensure at session end, in launcher-gone cleanup, and swept by `shotgun clean`. Never under /workspace, /home/dev, or the persistent .pi volume. No env var, no argv secret, no host path. Shotgun's own store is the source of truth; the secret is a transient copy. |
| D2 | Store: `~/.local/share/shotgun/signing/` → needs a NEW `Paths::PROTECTED_DIRS` entry (`.local/share/shotgun`) + paths_test. Dir 0700, `agent_ed25519` 0600 (OpenSSH, no passphrase), `.pub`, `key.json` {fingerprint, public_key, name, email, created, expires}. Atomic writes; refuse symlinked store dir. |
| D3 | Key generation shells out to host `ssh-keygen -t ed25519 -N ""`; missing → create fails with install hint. |
| D4 | `create`: `--name` and `--email` REQUIRED (no defaults from host git); warn if email equals host git user.email. `--expires` optional, default 30d, NO cap, accepts Nd / Nw / YYYY-MM-DD, no "never". Key usable through the displayed date; refused when today is after it. |
| D5 | `create` when a key exists: refuse, naming fingerprint + expiry, tell user to run `shotgun signing remove` first. |
| D6 | `remove`: y/N on a TTY + `--yes`; no TTY without --yes refuses (like `Clean.confirm`). Output names fingerprint, says to remove it from the forge too, notes running sessions keep their copy until they end. |
| D7 | `status`: fingerprint, identity, created, expires (+ days left), expired flag, store path. Exit 0 usable key; 1 missing or expired. No --json this cycle. |
| D8 | Approval binds `"signing" => true` only (added to the approval record only when set, so old approvals don't expire). Rotation does NOT re-prompt. Prompt line: `signing: hands the agent signing key to the session (readable inside it); commits signed as the agent identity`. |
| D9 | Missing/expired key: refuse in Plan.for before approval (so headless gets 2, never 75). Exit event `"refusal" => "signing_key_missing"|"signing_key_expired"` (+ expiry date). Headless ALSO prints a stderr JSON line `{"headless":"refused","reason":"signing_key_expired",...,"exit_code":2}`. No `usage:` line. Message names the fix (`shotgun signing create`, after `remove` if expired). |
| D10 | Check expiry at launch only; running sessions keep working. Near-expiry (≤7 days): summary line suffix `, in N days` and same in `status`. Never refuse early. |
| D11 | Author AND committer = agent identity (git config user.name/email in the clone). Clone also sets gpg.format ssh, user.signingkey <in-container path>, commit.gpgsign true, tag.gpgsign true. |
| D12 | Add `openssh-keygen` to container/Containerfile and the scaffold template. Custom images: session setup script checks for ssh-keygen and exits 127 with a clear message (like Agent.wrapper). Document in the image-contract section. |
| D13 | No-allowlist note, shown only when egress policy is not enabled, right after the signing summary line: `signing: egress is open, so the key can be copied out of this session; --egress or .pi-sandbox [egress] narrows that`. profiles.md adds that even allowlisted hosts can carry the key out. |
| D14 | Deliver verifies on host: `git -c gpg.ssh.allowedSignersFile=<tmp 0600> log --format=%H%x09%G?%x09%GF base..sha`, allowed-signers built from the SESSION RECORD's public key (so rotation/removal doesn't break it), no valid-before. Categories: agent (G + matching fingerprint) / unsigned (N) / other (anything else). Only sessions whose record has signing get a verdict; others unchanged. Host can't verify → "signatures not checked", still delivers, never fails/holds back. |
| D15 | Wording: `3 commits, all signed by agent key` · `1 commit, signed by agent key` · `2 commits, 1 unsigned` · `2 commits, none signed` · `4 commits, 1 unsigned, 1 not signed by agent key`. Optionally record `"signatures" => {agent,unsigned,other}` at mark_delivered (cut if tight). |
| D16 | Session record / launch event: `"signing" => {fingerprint, public_key, name, email, expires}` via Lifecycle.launch_fields — never the private key. |
| D17 | No CLI flag for signing this cycle; `.pi-sandbox` only. |
| D18 | `signing = true` without `git = true` refused in Override.resolve: `.pi-sandbox: signing = true needs git = true`. |
| D19 | Dry run (SHOTGUN_NO_LAUNCH) also refuses without a key; tests use a tmp-$HOME store fixture. |

## Touchpoints found by the planner (verify; line numbers approximate)
- Host state: Paths.home (lib/shotgun/paths.rb:51), PROTECTED_DIRS (paths.rb:68-75); atomic write pattern Approval.write_store (approval.rb:324-329).
- Git clone setup: Plan.for git branch (plan.rb:163-175), GitDir.identity (git_dir.rb:350-358), Session.setup_command (session.rb:382-394) — all clone git config lives there.
- Override keys: override.rb:317-404. Approval Request/to_record/lines: approval.rb:47-79,163-172; call plan.rb:153-157.
- Summary: plan.rb:229-256; egress policy.enabled plan.rb:151; Egress.summary_lines egress.rb:203.
- Podman argv: Launch.podman_args launch.rb:67-93 (Agent.args at :81). Per-launch resource lifecycle precedent: Egress.start/stop/sweep egress.rb:232-322; run_session/with_egress exe/shotgun:264-283,356-366; cleanup_session exe/shotgun:896-908; Clean ORDER clean.rb:61; Session.swap_id session.rb:257.
- Refusal precedent: Profile::NotAllowed profile.rb:45-53, handled exe/shotgun:120-129; ApprovalRequired#to_json_line error.rb:29-32; exit codes lifecycle.rb:32-34; launch_fields lifecycle.rb:110-131.
- Deliver: Item deliver.rb:29-31, prepare :158-165, line/width/commit_label :352-366, git wrapper :396-404, printable :370; mark_delivered session.rb:347.
- CLI dispatch exe/shotgun:10-26, USAGE :932-961, subcommand patterns scaffold :435-460 / clean :617-648, Clean.confirm clean.rb:409-418.
- Image: container/Containerfile:6-10, scaffold.rb:105-107, Agent.wrapper agent.rb:142-152.
- Docs: docs/profiles.md (repo + git section ~83-184, headless ~702-736, overrides ~672-700), ARCHITECTURE.md, STATUS.md, profiles_doc_test.rb.

## Follow-up decisions (2026-12-05, answering 00-overview.md "Open questions for the human")

| # | Decision |
|---|---|
| D20 | `create --expires` with a past date is refused as a usage error. `0d` is allowed (usable through today only). (Slice 01) |
| D21 | `signing remove` with no key: prints `no agent key`, exits 0 (idempotent). (Slice 02) |
| D22 | Extra deliver wordings: `1 commit, unsigned` · `1 commit, not signed by agent key` · `3 commits, none signed by agent key`. (Slice 05) |
| D23 | Fingerprint shown short (`SHA256:Qm4v…9xT`) in the launch summary and `create` output; full in `signing status`, session records and events. (Slices 01, 03, 07) |
| D24 | The `create` email-match warning compares against the GLOBAL git config only (`git config --global user.email`). (Slice 01) |
| D25 | Keep the optional D15 record: deliver writes `"signatures" => {"agent","unsigned","other"}` into the session record. (Slice 05) |

## Review-fix decisions (2026-12-05, after the adversarial review)

| # | Decision |
|---|---|
| D26 | Re-check the key just before handing it over (after approval/claim). Gone → refuse exit 2 with `signing_key_missing`. Fingerprint differs from the planned key → refuse exit 2 with a NEW reason `signing_key_changed`, message says to launch again. Same SigningRefused path (headless JSON line, exit event refusal). |
| D27 | `signing remove` also removes `shotgun-signing-*` copies whose session is not running, and reports how many. Running sessions keep theirs. |
| D28 | `signing remove` on a malformed `key.json`: after the same y/N (or --yes), deletes the key files anyway, says the store was malformed (no fingerprint shown). `create` still refuses until removed. |

Fix everything the review cross-validated, except the two disputed findings (deliver's `:unchecked` reason; capping verification) — user's call.

## Integration decision (2026-12-05, master gained `--git` / `--profile` supervisor flags)

| # | Decision |
|---|---|
| D29 | Supersedes D18's source rule: `signing = true` needs git mode from EITHER `.pi-sandbox` `git = true` OR the host `--git` flag. Without git mode from either source, still refused (exit 2). Signing itself still needs the per-repo approval (D8); `--git` grants no signing approval. |
