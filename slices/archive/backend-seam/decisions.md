# Backend seam: binding decisions

The user made these decisions on 2026-12-05. They bind every slice. If a slice seems to need something different, flag it and don't decide it.

Evidence: [spikes/bubblewrap-backend/findings.md](../../../spikes/bubblewrap-backend/findings.md), with detail in `findings-q1-seam.md` and `findings-probes.md`.

## Ordering
- **D1.** The bubblewrap spike ran before slicing. The seam has to cover every Podman-specific step listed in the spike's Q1 table and in its "Every Podman-specific step bwrap had to replace" list.
- **D2.** This cycle forks from master after `agent-commit-signing` landed (6153939). The seam absorbs signing's key transport. `KeyTransport::DEFAULT = PodmanSecret` stops being a global default and becomes the Podman backend's key transport.

## Guarantees
- **D3.** Each backend declares these 12 guarantees: repo-only writes, read-only host repo (git mode), secret masking, egress allowlist, resource limits, uid remap, image contract, nested engine (compose), gui socket, **no host environment**, **process/network/keyring isolation**, and **signing key delivery**. Podman keeps all 12.
- **D4.** Resource limits are required **only when set**: a host limit flag was passed or `.pi-sandbox` has `[limits]`. A launch that uses only the default limits doesn't require the guarantee.
- **D5.** The image contract is required **only when `.pi-sandbox` names `image` or `containerfile`**. A launch with neither key doesn't require it.
- **D6.** The other conditional guarantees are required when their trigger applies:
  - egress allowlist: when egress is on
  - nested engine: when the profile is compose or gui-compose
  - gui socket: when the profile is gui or gui-compose
  - read-only host repo: in git mode
  - signing key delivery: when signing is on
  - secret masking: when a mask is in effect

  repo-only writes, no host environment, and process/network/keyring isolation are always required. uid remap is required for compose and gui-compose, because nested uid mapping depends on it.

  *D6 is the orchestrator's reading of the pitch plus D3–D5. Ask the user before you change it.*

## Records and events
- **D7.** The Podman keys stay exactly as they are: `container`, `container_id`, `volume`, `state_volume`, and the "podman run exited" wording. Records and the `launch` event also gain **one nested `backend` object**, for example `{"name": "podman", "sandbox": <the backend's handle for the running sandbox, = container on podman>, "workspace": <git-mode workspace, = volume on podman, null outside git mode>}`. `SCHEMA` stays 1.
- **D8.** A record without a `backend` object is read as Podman. Existing records are never rewritten.
- **D9.** When a session's recorded backend isn't available on this host, `stop`, `kill`, `deliver` and `clean` refuse it with exit 2 and the message `session <id> was started on backend <name>, which is not available: <reason>`. They touch nothing.

## Boundary shape
- **D10.** The in-sandbox layout is a **shared contract** that every backend reproduces: `/workspace`, `/host` (git mode), `/home/dev`, `/opt/shotgun/state`, `/run/user/dev`.
- **D11.** **The backend owns the git-mode session workspace.** It prepares, locates, inspects and removes it. Podman keeps its named volume and in-sandbox clone byte for byte. Deliver and clean reach the workspace only through the backend.
- **D12.** The `podman:` keyword arguments (Egress, Lifecycle, Clean, KeyTransport) **keep their name**. They live inside the Podman backend.
- **D13.** Default for Q-7 (orchestrator's choice; flag it if it hurts): handles such as network names and volume names are still minted during planning, as they are today.

## Inherited from the pitch
- **D14.** Every `podman` argv and subcommand is byte-for-byte unchanged. The existing tests that pin them are the gate: they may move, but what they assert may not change.
- **D15.** `--backend <name>` is host-side only and defaults to podman. This cycle only `podman` is accepted. Anything else gets `shotgun: unknown backend "X" (available: podman)` with exit 2. `.pi-sandbox` can never choose a backend.
- **D16.** `--allow-backends <name,…>` works like `--allow-profiles`: host-side, works headless, and repeats intersect. A backend outside the set is refused with exit 2 before any prompt, and the `exit` event carries `refusal: "backend_not_allowed"`.
- **D17.** When the chosen backend is unavailable, the launch fails before any prompt, build or record: `shotgun: backend podman is not available: <reason>`.
- **D18.** `shotgun backends` lists the host's backends, whether each is available, its version, and the guarantees it keeps. The pitch shows the format.
- **D19.** The summary gains one line, `backend: podman (rootless)`. `shotgun sessions` gains a BACKEND column.
- **D20.** `docs/profiles.md` restates the guarantees per backend, in a single Podman column.
- **D21.** No second backend ships, and none of the bwrap-only work does.

## Confirmed after slicing (2026-12-05)
- **D22.** The user approved the bet on 2026-12-05 and skipped the stress test.
- **D23.** D9 is amended to keep today's exit codes. The refusal message stays as D9 words it. `stop`/`kill` exit 3 wherever they do today for a missing engine; every other D9 refusal exits 2. The pitch's No Go on exit codes holds.
- **D24.** The user confirmed D6 and D13 as written.
- **D25.** The user accepted every proposed default in 00-overview.md "Open questions for the user", items 2–7, 8b, 8c and 9, as binding. Item 8a is replaced by D23.
