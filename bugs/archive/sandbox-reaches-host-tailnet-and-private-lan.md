# Sandbox reaches the host's tailnet and private LAN, and docs don't say so

**Severity:** serious · **Where:** `docs/profiles.md:11-15` (`repo` intro), `docs/profiles.md:349-351` (Network egress), `container/egress-proxy.mjs:23-26,53-69` (proxy blocklist)
**Estimated effort:** hamilton
**Estimated value:** benjamin

Shotgun launches with no `--network` flag, so rootless podman uses pasta, which sends sandbox traffic out through the host's own sockets. A default sandbox therefore reaches the host's Tailscale tailnet (100.64.0.0/10, MagicDNS names included) and its RFC1918 LAN, not only the internet. `docs/profiles.md` says egress is "unbounded by default" and "reaches whatever the host's network can", but it never says that includes private networks. Under `--egress`, the proxy refuses loopback, link-local, multicast, unspecified and its own subnets, but not 100.64.0.0/10, RFC1918 or ULA (fc00::/7, which covers the tailnet's fd7a:115c:a1e0::/48). So an allowlisted name, or a wildcard, that resolves to a private address is let through.

**Repro:** (podman 6.2.1, pasta, netavark; host on a tailnet, LAN gateway at `10.0.0.1`. Peer addresses are replaced with placeholders.)

1. Tmp repo with one commit, `localhost/shotgun-agent:latest` built, then a probe script run in the sandbox: `exe/shotgun --yolo <tmprepo> -- sh /workspace/probe.sh`, where the probe runs `curl -k -s -o /dev/null -m 4 -w '%{http_code} %{remote_ip}' <url>`. Default `repo` profile, open egress. What was seen:
   - Tailnet peer A over HTTP (`http://100.x.y.z/`): `200`. Peer B's SSH banner via `nc 100.x.y.w 22`: `SSH-2.0`. Peer C on 443: TCP connects (curl rc 35, a TLS error from the peer).
   - MagicDNS: `getent hosts <peer>.<tailnet>.ts.net` returns `100.x.y.z`. `/etc/resolv.conf` lists `169.254.1.1` and the LAN gateway.
   - LAN gateway admin page (`http://10.0.0.1/`): `401` (the router's login).
   - A host service bound to `0.0.0.0`, reached through the host's own tailnet IP (`http://100.h.h.h:<port>/`): `200`. Through `host.containers.internal` (`169.254.1.2`): `200`.
   - A host service bound only to `127.0.0.1`, via `169.254.1.2`: refused (rc 7). pasta does not map host loopback, so "reaches host-published ports" is accurate for wildcard and non-loopback binds only. The host's LAN IP is also refused, because pasta gives the sandbox that same address.
2. In the tmp repo, a `.pi-sandbox` with `[egress] policy = "allowlist"` and `allow = ["<peer>.<tailnet>.ts.net", "*.<tailnet>.ts.net", "100.x.y.w", "10.0.0.1"]` (narrowing, so no approval is asked). Same launch:
   - Direct, ignoring the proxy (`curl --noproxy '*' http://100.x.y.z/` and `http://10.0.0.1/`): refused (rc 7). The internal network holds.
   - Through the proxy, `http://<peer>.<tailnet>.ts.net/` gets `200` with the peer's directory listing, and `https://` gets `200`. The name resolved through the host's resolver (MagicDNS) to 100.x.y.z, and the proxy allowed it.
   - Literals through the proxy: `https://100.x.y.w/` tunnels (rc 35, the peer's TLS) and `http://10.0.0.1/` gets `401`.
   - `https://example.com/` gets `403`, and is named after the session (`shotgun: egress refused example.com:443`).

**Impact:** on a workstation that is on a company tailnet or LAN, the agent can reach private services (internal web apps, SSH, routers, databases, other machines' wildcard-bound dev servers) with no prompt. Under open egress that is documented only as "the internet". The docs' blast-radius statement is wrong for the case that matters most. Under `--egress`, a `*.corp.example` wildcard whose names resolve to internal addresses (split DNS, MagicDNS) opens internal hosts on 80/443, though users expect the allowlist to mean "these public services". Explicit IP literals going through is arguably intended. Names and wildcards going through is the surprise.

**Fix direction:**
- At minimum, a docs fix in `docs/profiles.md` (`repo` intro and Network egress). Say that open egress includes the host's tailnet/VPN and private LAN, that MagicDNS and split-DNS names resolve, and that "host-published ports" means host services bound to wildcard or non-loopback addresses (reached via `host.containers.internal` or the host's tailnet IP). Also say that host loopback-only services are not reachable. AGENTS.md requires this file to follow any change in reach, and `test/shotgun/profiles_doc_test.rb` checks some of its wording.
- Proxy: add 100.64.0.0/10, 10/8, 172.16/12, 192.168/16 and fc00::/7 to the blocklist by default. A name would reach them only through an explicit opt-in, e.g. an exact IP literal, or a separate `allow_private` style key that needs approval. Small change, with tests in `egress_proxy_test.rb`.
- Blocking private ranges under open egress (a blackhole like `ip route add unreachable 100.64.0.0/10`, as a sibling project does) needs NET_ADMIN in a root init step. Shotgun's image contract has no root/NET_ADMIN init, so this is pitch material, not a bug fix. Other options to weigh there: pasta options, or a default-on proxy.

## Open Questions

- IPv6 was not probed. The tailnet's fd7a:115c:a1e0::/48 and LAN ULAs are assumed to behave like their IPv4 counterparts.
- The wildcard entry was not tested on its own. The tested name also matched the exact entry, but by `allowed()` the wildcard alone would match.
- Not checked: the `compose`/`gui-compose` nested-container paths, or hosts whose tailnet uses exit nodes or subnet routers (which would widen reach further).

## Decision

Fixed in part on `cycle/sandbox-bug-fixes` (d99c1d8): the egress proxy refuses an allowed name that resolves to a private address unless that address is listed too, and the docs state what open egress reaches. A real `--egress`-style launch was checked by hand. Punted: blocking private networks under open egress, which needs a pitch (the image contract has no NET_ADMIN init). An open-egress sandbox still reaches the tailnet and LAN. Verified on the merged branch with a rebuilt default image: 994 unit runs and every integration file green, except three `run_integration_test.rb` tests (HUP, TERM, parallel sessions), not run because they remove other sessions' sandboxes.
