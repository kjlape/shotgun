---
status: completed
pitched: 2026-09-28
started: 2026-09-28
completed: 2026-10-14
audited: ~
slices: slices/archive/sandbox-image-config/
---

# Sandbox image configuration

## Problem

Every project gets the exact same sandbox: one prebuilt image with one fixed set of tools. A Rust project and a Node project and a Python project all run in the same container, so the agent inside the sandbox frequently discovers the toolchain it needs is missing — or worse, half-present and the wrong version. The only workaround today is editing the globally shared image definition, which changes the sandbox for *every* repo on the machine and silently affects sessions in flight.

There's no per-project story at all: a repo can already pin its capability profile and whitelist extra host paths, but it can't say "this project needs a sandbox with X" in the same place.

## Appetite

One cycle. Scope is limited to letting a project name the image its sandbox runs — either pull an existing image or build from a Containerfile kept in the repo. No registry publishing, no multi-image setups, no image caching policy work.

## Solution

A project can declare what its sandbox runs, in the same per-repo config file it already uses for profile and paths:

```toml
# .pi-sandbox
profile = "repo"

# option A: use an image that already exists
image = "quay.io/me/rust-dev:latest"

# option B: build the image from a Containerfile in this repo
containerfile = "sandbox/Containerfile"
```

Both keys are optional and mutually exclusive; specifying both is a configuration error. Omitting both keeps today's behavior exactly: the default image, no new prompts.

**Pulling an image.** When `image` is set, the sandbox runs that image instead of the default. The image name is shown in the pre-launch summary line so the user always sees what's about to run. If the image isn't present locally, it's pulled before launch.

**Building from a repo Containerfile.** When `containerfile` is set, a Containerfile committed in the repo is built into a per-repo image and used for the sandbox. Because that file lives in the writable workspace — anyone (or any agent) can edit it — building from it is a *capability grant*, the same trust level as whitelisting host paths:

```
shotgun
  sandbox/Containerfile requests: build the sandbox image from this file

    5 instructions (FROM alpine … USER dev)

  Approve? [y/N]
```

**Scaffolding a starting Containerfile.** Writing a contract-correct Containerfile from scratch is a chore: the user has to know which user, uid/gid, and layout the launcher expects. So instead of leaving them to reverse-engineer the default image, `shotgun` can generate a working starting point — a scaffold command drops a commented, ready-to-customize Containerfile into the repo and adds the config key naming it. The scaffold is *the default image's recipe with comments marking the customizable parts*, so it passes the contract by construction and the user's edits start from something that already builds. It's a pure convenience: it creates the file and sets the key — nothing else. It doesn't approve anything or run a build; the first `shotgun` launch treats it like any other new Containerfile and prompts.

The first launch prompts once, like path approvals do, and the approval is remembered per repo. Subsequent launches are silent — *until the file changes*. Editing the Containerfile (or its git-tracked content differing from what was approved) re-prompts, so a stale approval never builds new instructions the user never saw. The prompt shows what changed since the approved version.

```
shotgun
  sandbox/Containerfile changed since approval:
    + RUN apk add chromium
  Re-approve? [y/N]
```

**A note on naming a pulled image.** Naming an image in `.pi-sandbox` is deliberately *not* an approval-gated grant in this cycle: any image it names has to already exist on the host or in a registry the user configured, and the user is the one who runs `shotgun` from that repo and sees the name in the summary. Gating it would add a prompt to every fresh clone with no additional protection, since the config file's other keys (profile, paths) are already trusted-or-validated without prompts.

What the built image must deliver is a *contract*, not a specific recipe: the sandbox user, its uid/gid, and the working layout the launcher expects have to match what the default image provides, because repo-file ownership and (for compose profiles) nested container plumbing depend on it. A Containerfile that breaks the contract fails at build or launch with a message saying which expectation it broke, rather than a mysterious runtime failure.

```
repo with .pi-sandbox        user runs `shotgun`
        │                          │
        │ image = "quay.io/..."    │
        ├──────────────────────────┤  summary shows the image name
        │                          │  → launch (pull if missing)
        │                          │
        │ containerfile = "..."    │
        ├──────────────────────────┤  first time or changed → approval prompt
        │                          │  approved → build → launch
        │                          │  unchanged since approval → silent build-check → launch
```

## Rabbit Holes

- **Remote image identity pinning.** Verifying a pulled image against a digest the repo pins is tempting but drags in trust-policy questions (who vouches for the digest?) and registry-failure UX. The user pulling from a registry they configured is enough for this appetite.
- **Signing or scanning repo Containerfiles.** The change-detection approval already gives the user a look at every instruction version; CVE scanning of the resulting image is a different product entirely.
- **Per-profile or per-branch images.** Different images for different capability profiles, or for the current git branch, multiplies the config surface and the approval bookkeeping. One image per repo, period.
- **Image build caching strategy.** Rebuilding only when base layers changed, sharing layers across repos, pruning old per-repo images — performance work with no correctness payoff for the first cut. A naive build-if-stale is fine.
- **Letting the Containerfile key add extra host mounts or capabilities.** A Containerfile is a build recipe, not a second config file; anything that widens sandbox reach (mounts, devices, sockets) stays in the keys that already exist and already go through their own checks. Don't tunnel new grants through build instructions.
- **Auto-discovering a Containerfile.** Picking one up just because it's in the repo means the repo can grant itself a build without the user ever seeing the key. It stays an explicit declaration.

## No Gos

- Does not publish or push images anywhere.
- Does not support more than one image or Containerfile per repo.
- Does not manage, prune, or garbage-collect the images it builds.
- Does not gate the pulled-image key behind an approval prompt (the Containerfile key is the gated one).
- Does not change the default image or how it's built today.
- Does not let a Containerfile request host paths, devices, or any sandbox capability beyond what the config file already grants.