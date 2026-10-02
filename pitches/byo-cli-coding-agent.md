---
status: draft
pitched: ~
started: ~
completed: ~
audited: ~
slices: ~
---

# Bring your own CLI coding agent — pitch stub

## Problem

Shotgun's sandbox and delivery workflow should be useful regardless of which CLI coding agent a user prefers. Its coupling to pi makes using another agent harder than simply choosing a command, particularly when that agent needs its own installation, configuration, or authentication.

## Appetite

TBD.

## Solution

Decouple Shotgun's sandbox and session workflow from pi. Users should be able to select and run their preferred CLI coding agent while retaining Shotgun's isolation and delivery guarantees.

Provide a minimal plugin or configuration system that describes what an agent needs to run: its command, availability in the sandbox, and explicitly permitted configuration and authentication inputs. Pi should be one supported integration rather than a requirement.

TBD: configuration versus plugins, supported initial agents, installation experience, credential handling, defaults, and compatibility expectations.

## Rabbit Holes

- Do not build a general-purpose plugin framework when a small agent integration surface would suffice.
- Do not widen access to the user's home directory or credentials merely to make an agent work.
- Do not normalize every agent's features or conversation format; the job is to run the user's chosen CLI safely.

TBD: remaining scope risks.

## No Gos

- Does not require pi to use Shotgun.
- Does not grant agents unrestricted access to host configuration or credentials.
- Does not replace the chosen agent's own interaction model.

TBD: remaining exclusions.
