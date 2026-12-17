# Bubblewrap spike: findings

Spike scope: [00-scope.md](00-scope.md). Detail:

- [findings-q1-seam.md](findings-q1-seam.md): Q1, every Podman-specific step in the code and the proposed backend interface.
- [findings-probes.md](findings-probes.md): Q2–Q4, live bwrap probes with argvs and transcripts. Probe code and transcripts are in [probe/](probe/).

Exploration only. No product code changed.

## Answers

**Q1: where does Podman leak through?** It leaks through 73 sites on master and 12 more on `cycle/agent-commit-signing`:
- 21 are backend-generic.
- 34 are Podman-specific and stay in a Podman backend. In 12 of these only the syntax is Podman's.
- 16 are guarantees only Podman keeps today, 9 of them the image contract.

Seven sites patch the podman argv after it's built. They should become inputs to one render step that works from a neutral launch description. The proposed interface is drawn in terms of guarantees and has four groups:
- **availability and guarantees**
- **launch description → argv**
- **session workspace:** locate, inspect and remove it, for deliver and clean
- **process lifecycle:** running, stop, kill

**Q2: can bwrap keep the posture?** Yes for file visibility and writes: the bwrap argv matched a real podman launch on every check. A naive translation widens the sandbox four ways compared with podman:
- W1: host network namespace (abstract sockets, loopback-only services)
- W2: the full host environment
- W3: the host session keyring (a fake secret was read from inside)
- W4: `/proc/keys`

Each widening was closed by a probed fix. They are mandatory rules for a bwrap backend.

**Q3: what's missing on bwrap?**
- **gui** keeps its guarantee.
- **compose** only gets a degraded single-uid nested engine. Uid mapping for nested containers blocks it.
- **uid remap, the image contract and the egress allowlist** are not kept.
- **Limits** are kept only via `systemd-run --user --scope`.
- **Git mode** can't use a linked worktree of the host repo: committing needs the host `.git` writable, which is a widening. A session-private seeded clone keeps the guarantee and passed the full round trip through today's `deliver`.
- **Teardown:** pasta orphans the sandbox when the launcher is SIGKILLed.
- **TTY:** `--new-session` breaks window resize.

**Q4: selection.** `--backend` and `--allow-backends` each fit as one table entry in the CLI parser. `.pi-sandbox` already rejects a `backend` key.

## Recommendation

- **Bwrap pitch:** warranted for the repo and gui profiles, with the W1–W4 fixes as non-negotiable rules, a session-private git dir in git mode, and an up-front refusal for every guarantee bwrap doesn't keep.
- **Backend-seam pitch:** draw the seam where Q1's interface and the 26 replaced steps in the probes doc say.

## Decisions taken from these findings (2026-12-05)

- **The guarantee list grows by three.** Every backend declares these and the launch check enforces them. Both halves of the spike found them independently:
  1. **No host environment.** The sandbox starts with an empty environment plus only what Shotgun sets (Q1 row 71, probe W2).
  2. **Process, network and keyring isolation.** No reach into the host network namespace (abstract unix sockets, loopback-only services), the host kernel keyring or host processes (Q1 S1, probes W1, W3, W4).
  3. **Signing key delivery.** The agent's signing key reaches the sandbox only as a transient, agent-owned, read-only copy, never as a host path (Q1 S1–S5).

  [pitches/archive/backend-seam.md](../../pitches/backend-seam.md) is updated to match.

## Still open

- **Seam questions** (Q-2 to Q-10 in [findings-q1-seam.md](findings-q1-seam.md#4-open-questions)) go to the user before the seam slices are drafted.
- **bwrap-only questions** (git-mode layout, compose, tools under `$HOME`, pasta lifecycle, seccomp scope, TTY) belong to the later bubblewrap pitch.
