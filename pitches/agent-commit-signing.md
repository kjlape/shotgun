---
status: pitched
pitched: 2026-12-05
started: ~
completed: ~
audited: ~
slices: ~
---

# Signed agent commits with a dedicated agent key — pitch

## Problem

Commits that come out of a git-mode session carry my own `user.name` and `user.email` and no signature. Once a delivered branch is merged and pushed, nothing tells an agent commit apart from one I wrote. On a forge that shows signature status, every agent commit sits next to my signed commits as "Unverified". If I require signed commits on a branch, I can't land agent work without re-signing it myself.

The obvious workaround is worse than the problem: hand the sandbox my own signing key, or my host's gpg-agent or ssh-agent socket. Either one gives an agent that can be prompt-injected the power to sign anything as me, and the socket breaks the rule that the sandbox never holds a host socket.

The job: agent commits should show up as Verified, under an identity that is clearly the agent's and not mine, without giving the sandbox anything of mine.

## Appetite

One cycle. Scope is limited to git-mode sessions: one agent signing key per user, managed by Shotgun, handed to sessions that ask for it. There is no signing at delivery time, no GPG, and no change to launches that don't opt in.

## Solution

### One agent key, managed by Shotgun

The user creates a dedicated agent signing key once. Shotgun makes it, stores it in Podman's secret store (not as a file Shotgun mounts), and prints the public half to register with their forge:

```
$ shotgun signing create --name "Kaleb's agent" --email agent+shotgun@example.com --expires 30d
→ created agent signing key SHA256:Qm4v…9xT
  identity: Kaleb's agent <agent+shotgun@example.com>
  expires:  2027-01-04 (Shotgun stops using it after this date)
  no passphrase: sessions run unattended, so a passphrase would sit next to the key

  register this public key as a *signing* key on your forge:
  ssh-ed25519 AAAAC3Nz…  agent+shotgun@example.com
```

`shotgun signing status` shows the fingerprint, identity and expiry. `shotgun signing remove` deletes the key; the user must also remove it from their forge, and the command says so. Rotating means `remove`, then `create` again.

The key is an SSH signing key because forges and git verify those without any GPG tooling.

### Repos opt in

```toml
# ./.pi-sandbox
git = true
signing = true
```

`signing = true` hands a credential to the sandbox. Like other capabilities beyond detection, it needs the user's one-time approval for that repo. It requires `git = true`, and Shotgun refuses the config otherwise.

When it's on, the pre-launch summary says so:

```
$ shotgun ~/dev/client-rails
→ detected profile: repo
  read-only: ~/dev/client-rails → /host
  private clone: session 20261205-093012-7c1d → /workspace (branch shotgun/20261205-093012-7c1d)
  signing: agent key SHA256:Qm4v…9xT as Kaleb's agent <agent+shotgun@example.com>, expires 2027-01-04
  launching agent…
```

Inside the session, the agent's clone commits under the agent identity and signs every commit by default. No host path or host socket is added to the sandbox; the key reaches it through Podman's secret mechanism.

If the key is missing or expired, Shotgun refuses to launch and says how to fix it (`shotgun signing create`). It does not quietly fall back to unsigned commits. In `--headless` mode this is the same exit 75 with a JSON reason that other unmet launch requirements produce.

### Delivery says what's signed

The agent controls its own clone, so it can turn signing off or commit around it. Delivery doesn't trust the agent to have signed; it reports what actually arrived:

```
$ shotgun deliver
→ delivering agent work from 2 completed sessions:
    shotgun/20261205-093012-7c1d  3 commits, all signed by agent key  "Add slugs to route helpers"
    shotgun/20261205-101544-e02a  2 commits, 1 unsigned               "Fix flaky asset test"
  delivered 2 branches to ~/dev/client-rails
```

Unsigned commits are reported, not held back. The branch still lands, and the user decides what to do with it.

### What the signature means

It is worth spelling out, because a Verified badge invites more trust than it has earned:

- **It does mean** the commit was made by something holding the agent key: a Shotgun session, unless the key has leaked.
- **It does not mean** a human reviewed the commit, or that the commit was made inside the sandbox. The key is readable from inside the session, and network egress isn't restricted yet. Treat the key as something that will eventually leak.
- **The real controls** are a distinct identity, a short expiry, and easy removal. A passphrase is not one of them.

## Rabbit Holes

- **Don't add a passphrase.** An unattended agent needs the unlocked key, so the passphrase has to live where the agent can reach it, or in an agent process inside the container that has already unlocked it. Either way, whatever can steal the key can also use it. It would only protect the key at rest on the host, which the secret store already covers about as well. Supporting a passphrase invites prompt plumbing and pinentry work for no real protection.
- **Don't forward the host's ssh-agent or gpg-agent.** It is a host socket, which the hard rule forbids. It also gives the agent a signing oracle for the user's own keys, which is worse than handing it a separate key.
- **Don't sign or re-sign on delivery.** A host-side signer the sandbox never touches is the stronger design, but it rewrites commit IDs, and the agent-git-commits cycle explicitly ruled out rewriting on delivery. It is a separate pitch.
- **Don't rely on the forge for expiry.** SSH signing keys have no expiry the forges enforce. Shotgun's date is a promise about when Shotgun stops handing the key out, not about when signatures stop verifying. Revocation happens on the forge and is the user's job. Don't build a forge API integration to automate it.
- **Don't bind-mount a key file.** A key file under the user's home directory would need a new allowance in the path checks. The secret store gets the key in without widening what the sandbox can see on the host.
- **Don't do per-repo keys yet.** Per-repo keys would shrink the blast radius, but they multiply the create, register and rotate chores. Wait until one key proves to be the bottleneck.

## No Gos

- Does not sign commits outside git mode.
- Does not give the sandbox any of the user's own keys, agents or sockets.
- Does not support passphrase-protected agent keys.
- Does not support GPG keys.
- Does not sign or re-sign commits at delivery, and does not change delivered commit IDs.
- Does not hold back delivery of unsigned commits.
- Does not register, rotate or revoke keys on any forge.
- Does not launch with an expired or missing key when `signing = true`.
