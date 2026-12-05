# Network egress policy

**Status:** built 2026-12-05 on `cycle/unattended-app-readiness` (D3 in [unattended-app-readiness-roadmap.md](../unattended-app-readiness-roadmap.md)), as designed below.

**Priority:** P1 for unattended use (D3), P3 in [fleetd-integration-roadmap.md](../fleetd-integration-roadmap.md) · **Where:** new `lib/shotgun/egress.rb` (allowlist, sandbox argv, proxy lifecycle), new `container/egress-proxy.mjs` (the proxy, baked into the agent image), `lib/shotgun/override.rb` (`[egress]` table), `exe/shotgun` (`--egress` flag, proxy start and teardown around the launch), `lib/shotgun/launch.rb` (network flags in every profile), `lib/shotgun/approval.rb` (hosts added under `--egress`), `lib/shotgun/plan.rb` (summary lines), `README.md` (Known Limitations)

**Scenario:** Shotgun bounds the filesystem and exec namespace, not the network. A sandboxed agent can reach anything the host network can, which matters for client confidentiality: whatever the agent can read, it can send anywhere. Secret masking (D2) narrows what it can read; this narrows where it can send.

**Decision (2026-12-05):** an opt-in allowlist proxy. Off by default, so existing users see no change, and the README says plainly that egress is unbounded by default. When enabled, egress is deny-by-default: an HTTP(S) proxy allows listed hosts and the sandbox's network otherwise cannot reach the outside. It is enforced at the outer sandbox's network namespace, so nested compose containers are covered by the same policy.

## Design

**Turning it on.** Either of:

- `.pi-sandbox`:
  ```toml
  [egress]
  policy = "allowlist"           # "open" (the default) or "allowlist"
  allow = ["*.mycorp.example"]   # added to the built-in list
  defaults = false               # optional: drop the built-in list, keep only `allow`
  ```
- `shotgun --egress <repo>`: the host-side switch, for a supervisor (a workflow runner) or a user who wants the policy to hold whatever the repo says. It enables the policy with the built-in list.

Enabling or narrowing needs no approval: compared with open egress, every allowlist only restricts. Two rules keep the host-side flag in charge, because `.pi-sandbox` sits in the writable workspace and the agent can edit it for the next launch:

- Under `--egress`, `policy = "open"` in `.pi-sandbox` is ignored (the flag wins) and the summary says so.
- Under `--egress`, `.pi-sandbox` `allow` hosts that are not in the built-in list widen the host's policy, so they are part of the approval request like a `~/` path; a headless launch never approves them (exit 75). Without the flag they are not a grant. `defaults = false` only narrows and never asks.

**Built-in list** (`Egress::DEFAULT_HOSTS`): the model APIs (`api.anthropic.com`, `api.openai.com`), RubyGems (`rubygems.org`, `index.rubygems.org`), npm and yarn (`registry.npmjs.org`, `registry.yarnpkg.com`, `repo.yarnpkg.com`), GitHub (`github.com`, `codeload.github.com`, `objects.githubusercontent.com`) and the common container registries with their blob CDNs (Docker Hub: `docker.io`, `registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com`, `production.cloudfront.docker.com`; `ghcr.io`, `pkg-containers.githubusercontent.com`; `quay.io`, `*.quay.io`).

**Host syntax.** An exact name (`api.example.com`) or a wildcard `*.example.com`, which matches any subdomain but not `example.com` itself. Names are case-insensitive; an IPv4 literal is allowed as an exact entry. Refused: ports (`host:8443`), schemes, paths, a bare `*`, and a wildcard over a single label (`*.com`), which would be open egress in practice. Ports are fixed to 443 and 80.

**Mechanism.** Per launch, Shotgun creates:

1. an internal podman network, `shotgun-egress-<hex>` (`podman network create --internal --disable-dns`). Netavark gives an internal network no gateway and no NAT: a container on it gets an address and a route for the subnet, nothing else. With DNS disabled there is no aardvark-dns on it either.
2. a proxy container, `shotgun-egress-<hex>`, on that network (at the subnet's second address) and on podman's default `podman` network, which has the way out. It runs `container/egress-proxy.mjs` with node from the default agent image, so there is no new image or dependency. It gets no mounts, no host sockets and no `$HOME`: its whole input is the listen address and the allowlist in two environment variables. It runs read-only, with every capability dropped, `no-new-privileges` and `net.ipv4.ip_forward=0`.

The sandbox then runs with `--network shotgun-egress-<hex>`. It has no route off its subnet, and the only other host on the subnet is the proxy, so a direct connection fails with `Network unreachable` whether or not the program honors `HTTP_PROXY`. The proxy does not route packets; it only accepts proxy requests. Shotgun sets `HTTP_PROXY`, `HTTPS_PROXY` (both cases) and `NO_PROXY=localhost,127.0.0.1,::1` in the sandbox for convenience; the control is the network, not the variables.

The sandbox's own netns belongs to the rootless user namespace podman created it in, a parent of the container's user namespace, so the agent (even as root in a nested engine, or with `seccomp=unconfined` in `compose`) cannot add a route or an address to it. Even with a route via the proxy, the proxy's netns does not forward.

**DNS.** The sandbox gets `--dns 127.0.0.1`, where nothing listens, so a lookup fails at once and the host's resolver addresses aren't shown to it. Nothing needs it: `CONNECT host:443` carries the name and the proxy resolves it. A raw query to `8.8.8.8` has no route. DNS tunnelling is therefore closed too.

**The proxy** accepts `CONNECT host:port` (TLS tunnels; it never sees inside them) and absolute-form plain `http://` requests (one per connection, sent with the URL's `Host` and `Connection: close`; a mismatched `Host` header or a chunked body is refused, and anything pipelined after the request is dropped, so every request that goes upstream is one the proxy checked). It allows a request when the host matches the allowlist and the port is 443 or 80, and answers `403` otherwise. It resolves names itself, once per request, and connects to the address it checked, refusing loopback, link-local, multicast, unspecified addresses and its own subnets (an allowlisted name must not become a way into the host's or the podman network's local services). It logs one line per decision; when the session ends, Shotgun prints the hosts it refused so the user can tune the list.

**Nested compose.** The nested engine's containers use slirp4netns, a userspace NAT whose outbound sockets are opened in the outer sandbox's netns, so they inherit the same no-route rule; they reach the proxy by address like the sandbox does. Podman passes the proxy variables into nested containers (`http_proxy = true` is its default), and nested image pulls honor them, which is why the container registries' CDNs are on the built-in list.

**Lifecycle.** After approval and any image build, the CLI sweeps leftovers, creates the network, starts the proxy and waits for it to listen, then pins its address into the launch argv (the plan carries a placeholder, since podman assigns the subnet at launch). The proxy and network are removed in an `ensure` after the session, which also runs after `Runner`'s HUP/TERM teardown. If shotgun itself is SIGKILLed, the next launch with the policy on sweeps any `shotgun-egress-*` network more than a minute old that no sandbox is attached to (the age keeps it from racing a launch in progress). `SHOTGUN_NO_LAUNCH` creates nothing and prints the argv with the placeholder.

**Visibility.** The pre-launch summary and the dry run show `egress: open (unrestricted …)` or `egress: allowlist (from --egress|.pi-sandbox) …` and the allowlist, built-in hosts and added hosts on separate lines.

**Alternatives rejected.**

- `--network none` plus a proxy reached through a host unix socket: a new host socket in the sandbox and a host-side process parsing the agent's traffic, and nested slirp4netns containers would have no way to it.
- nftables rules inside the sandbox's netns: the sandbox would need `CAP_NET_ADMIN` over its own netns to install them, and anything with that capability can remove them.
- pasta's own port and address options: pasta has no per-host allowlist, and filtering by IP can't follow CDNs.
- an off-the-shelf proxy image (squid, tinyproxy): a new external image to pull and trust; the proxy here is about 200 lines in the image Shotgun already builds.

## Limits (documented, not fixed)

- Off by default. A repo's `.pi-sandbox` can turn its own policy off for the next launch (the file is agent-editable); use `--egress` when the policy must hold.
- An allowlisted host that accepts uploads is still a channel: a forwarded API key for the model API, a GitHub push with a token, a package publish. The policy bounds where data can go, not what an allowed host accepts.
- Ports other than 443 and 80 are not offered (no `git://`, no SSH to GitHub: use https remotes).
- Tools that ignore proxy variables fail rather than leak; that is the point, but some (a few language package managers, raw sockets) need configuring.
- The proxy uses the default agent image (`localhost/shotgun-agent:latest`) even when `.pi-sandbox` names another image; it must be built and current (it carries `/usr/local/lib/shotgun/egress-proxy.mjs`).
- A launch killed with SIGKILL leaves its network and proxy until the next launch with the policy on sweeps them.

**Tests:** unit tests for the `[egress]` table and host validation, the policy resolution (flag vs `.pi-sandbox`, `defaults = false`, hosts added under the flag), the sandbox argv in every profile, address pinning and the summary; approval tests for hosts added under `--egress`; CLI tests for the summary, the dry-run argv and the headless refusal; integration tests that under the policy `curl https://api.anthropic.com` connects through the proxy while `https://example.com` is refused, a direct connection that ignores the proxy fails, a raw DNS query to `8.8.8.8` fails, the same holds from a nested container in the `compose` profile, and the network and proxy are gone afterwards.

**Open questions:**

- A key-holding proxy (the agent never sees the model API key) would fit here later; out of scope (D1 decided a read-only file forward).
- Per-host port lists (`host:8443`) if a real need appears.

## Decision

Built as designed on `cycle/unattended-app-readiness` (D3 in the unattended app readiness roadmap) and archived 2026-12-05 at the cycle's wrap-up. The policy stays opt-in (`--egress` or `.pi-sandbox` `[egress]`), and README Known Limitations 8 says egress is unbounded without it. The open questions above stay open: no key-holding proxy and no per-host ports. The cycle's acceptance test (`test/shotgun/unattended_acceptance_integration_test.rb`) checks that, under `--egress`, a non-allowlisted host fails through the proxy and directly, while an allowlisted one answers.
