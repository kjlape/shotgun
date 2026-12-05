# Per-launch resource limits

**Status:** built 2026-12-05 · **Priority:** P3, hardening, deliberately behind the minimal integration (see [fleetd-integration-roadmap.md](../fleetd-integration-roadmap.md)) · **Where:** `lib/shotgun/launch.rb` (podman argv)

**Scenario:** an unattended agent runs away (fork bomb, memory leak, disk fill) and starves the host or other sessions.

**Proposal:** per-launch CPU, memory, pids and disk caps as podman flags, with defaults for headless mode.

**Tests:** the argv carries the flags; an integration launch that exceeds a cap is contained without affecting the host or another session (repro in `bugs/` first).

**Open questions:** per-session defaults depend on host sizing; start with explicit flags and no default outside headless.

**Built (2026-12-05, `cycle/unattended-app-readiness`, roadmap item D9).** Decisions:

- **On by default, sized from the host.** A runaway spec run or Chrome leak must not starve the host, and an opt-in nobody passes protects nothing, so every launch (attended or headless) gets: memory = half the host's `MemTotal` (rounded down to whole GiB; never under 512 MiB), with `--memory-swap` equal to it (no swap beyond the limit: a leak meets the cgroup's OOM killer instead of swapping the host to a crawl); CPUs = three quarters of the CPUs the launcher may run on (at least one); pids = 4096 (podman's own default is 2048, which a Rails spec run with Chrome, Postgres and a parallel runner can exceed: pids counts threads; 4096 still stops a fork bomb). Several parallel sessions can together still use the whole host; a supervisor running many should pass lower limits.
- **The host's flags set any value:** `--memory <size>` (podman's syntax, `512m`, `8g`), `--cpus <n>` (fractional ok, at most the host's CPUs) and `--pids-limit <n>`; `max` lifts a limit (`--pids-limit max` becomes podman's `-1`, since omitting it would leave podman's 2048). They are host-side like `--agent`/`--egress` and combine with `--headless`.
- **`.pi-sandbox` `[limits]` can only lower.** `memory`, `cpus`, `pids` (same syntax, no `max`). A value above the default is capped to the default and the summary says so (`.pi-sandbox memory 64g capped to the default (raise it with --memory)`). `.pi-sandbox` is agent-editable; letting it raise limits would let an agent lift its own next launch's protection.
- **No approval for raising.** Limits never change what the sandbox can see or reach, so the approval system (which guards visibility) isn't involved: raising is simply a host flag, and the repo file can't raise at all.
- **Where:** `Limits.args` in `Launch`'s base argv (before `-w`), so every profile carries them. Disk is not capped: the rootless overlay/volume storage has no per-container quota without XFS project quotas; out of scope.
- **Nested containers are bounded (verified).** Rootless podman 6.1 on cgroups v2 with `cpu memory pids` delegated to the user (systemd's `user@.service`): the sandbox gets a private cgroup namespace, and the nested engine's containers land in the same cgroup subtree (the nested container sees `0::/` and the outer `memory.max`). A nested `busybox` writing 900 MiB through `tail` under `--memory 512m` is OOM-killed (`docker run` exits 137) while the sandbox's shell continues. The kernel's hierarchical accounting is what holds: nothing inside can move a process out of the delegated subtree. On a host whose user slice lacks a controller, podman refuses the matching flag; pass `--cpus max` (and so on) to drop it.
- **Shown everywhere a supervisor looks:** the summary (`limits: memory 61g (no swap), cpus 24, pids 4096 (defaults)`, with each non-default source named), the dry run's argv, and `limits` in the record and `launch` event: `memory` (podman string or null), `memory_bytes`, `cpus`, `pids` (null = unlimited), `sources` (key → `default`, the flag, or `.pi-sandbox`), `capped`.

**Tests:** `limits_test.rb` (defaults, parsing, `.pi-sandbox` validation, flag precedence, capping, argv, summary, record), `override_test.rb`, `plan_test.rb` (argv in `repo` and `compose`, flags with a capped `.pi-sandbox`), `cli_lifecycle_test.rb` (summary, dry-run argv and `launch` event; a malformed flag refused) and `limits_integration_test.rb` (real podman: the cgroup carries the limits and the defaults, a memory hog is OOM-killed while the session goes on, a fork bomb hits the pids limit, a nested compose container is killed at the outer memory limit).
