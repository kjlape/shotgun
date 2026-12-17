# Sandbox container keeps running, orphaned, after its terminal or herdr pane goes away

**Severity:** serious · **Where:** `lib/shotgun/runner.rb:21` (`Runner.run`), `lib/shotgun/launch.rb:41` (`podman run --rm -i -t`)
**Estimated effort:** hamilton
**Estimated value:** hamilton

When the terminal hosting a `shotgun` session goes away, the host-side `shotgun` and `podman run` processes die but the container keeps running with no tty. Observed with herdr 0.9.1: closing a pane, and restarting the herdr server, each left the sandbox container running (`podman top` showed the agent as PID 1). Found by the herdr interface spike (`spikes/herdr-interface/findings.md`, Q4 and Q1; `report.md` "Findings against Shotgun" item 1).

**Repro:** (from the spike, not re-run here) in a herdr pane run `shotgun <repo>` and let the agent start, then either `herdr pane close <pane>` or `herdr server stop` and start the server again. `ps` shows no `shotgun` or `podman run` process, `podman ps` still lists the container. With pi told "Remember the codeword PLUM-7" the conversation still existed inside the orphan after the restart. Detach and reattach of the herdr client (as opposed to the server) left everything running normally, so those are fine.

**Impact:** the orphan keeps its mounts of the repo (writable) and the forwarded read-only config until someone runs `podman stop`, and an agent mid-task keeps running with nobody watching and no way to re-attach (Shotgun has no re-attach command). It matters most for unattended or long runs. `--rm` only cleans up after the container exits. What I checked in code: `Runner.run` spawns podman, ignores SIGINT only, and installs no handler for SIGHUP or SIGTERM and does not name the container or record its id, so nothing on the Shotgun side stops it; the session label (`Session::LABEL`) exists but no code stops containers by it on exit.

**Fix direction:** have `Runner.run` give the container a name or `--cidfile` and, on SIGHUP/SIGTERM (and in an `ensure` after podman exits), `podman stop` it with a short timeout. Alternatively or additionally, find out why podman's own signal proxy does not stop the container when its parent dies (see Open Questions). Add an integration test that sends SIGHUP to the `shotgun` process and asserts the container is gone. Any herdr integration (see `pitches/archive/byo-cli-coding-agent.md`) should not ship before this.

## Open Questions

- Not herdr-specific by mechanism: the code path is the same for any terminal (closing a terminal window, ssh drop, tmux kill-pane), but only herdr 0.9.1 was observed. Other terminals are untested; whether they send SIGHUP to the whole process group or only the foreground process affects the result.
- Whether the container would stop if `shotgun` handled SIGHUP, and whether `podman run` itself gets SIGHUP/SIGKILL in the herdr cases, was not tested; the spike's "stop on SIGHUP" suggestion is unverified.
- `podman attach <id>` on an orphan was not tried, so whether re-attaching is a viable alternative to stopping is unknown.
- herdr 0.9.1 was used; the latest documented stable is 0.9.5 and was not retested.

## Decision

Fixed for SIGHUP and SIGTERM on `cycle/bug-sweep-2026-10-23` (ea79ecf). `Runner.run` names the container `shotgun-<8 hex>`, traps HUP and TERM, and runs `podman stop --ignore --time 5`, again in an `ensure` if the signal or a dying `podman run` left it running. Verified against real podman: before the fix HUP/TERM to shotgun, or HUP/KILL to the whole process group, left the container running; the new integration tests fail without the change. All launch paths go through `Runner.run`, but compose and gui were not separately tested.

Not fixed: SIGKILL of `shotgun` itself still orphans the container (it can't be caught). Not run: a real tty session, real herdr, other terminals, `podman attach` on an orphan, herdr 0.9.5.
