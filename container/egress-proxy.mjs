// Shotgun's egress proxy (enhancements/archive/network-egress-policy.md).
//
// Runs in its own container, built from this image, attached to two podman
// networks: the sandbox's internal network (no route out) and podman's
// default network (the way out). It is the sandbox's only path off its
// internal network, so it is where the allowlist is enforced; HTTP_PROXY in
// the sandbox is a convenience, not the control. It is given no mounts, no
// host sockets and no $HOME: only the listen address and the allowlist, as
// environment variables.
//
//   SHOTGUN_EGRESS_LISTEN  "<ip>:<port>" on the internal network
//   SHOTGUN_EGRESS_ALLOW   comma-separated hosts: "api.example.com" (exact)
//                          or "*.example.com" (any subdomain, not the apex)
//
// Two request forms, both limited to ports 80 and 443:
//   CONNECT host:port          a TLS tunnel (https); the proxy never sees
//                              inside it, so the check is on the CONNECT host
//   GET http://host/path ...   plain http, forwarded with Connection: close
// The proxy resolves names itself, so the sandbox needs no DNS at all. A name
// that resolves to loopback, link-local, multicast, an unspecified address or
// one of the proxy's own subnets is refused: an allowlisted name must not
// become a way to reach the host's or the podman network's local services.
// Each decision is one log line ("allow …" / "deny …"); shotgun reads the
// denials back when the session ends.
import net from "node:net";
import dns from "node:dns";
import os from "node:os";

const PORTS = new Set([80, 443]);
const HEAD_LIMIT = 64 * 1024;
const HEAD_TIMEOUT_MS = 30_000;
const IDLE_TIMEOUT_MS = 15 * 60_000;

const [listenHost, listenPort] = (() => {
  const raw = process.env.SHOTGUN_EGRESS_LISTEN || "";
  const at = raw.lastIndexOf(":");
  if (at < 1) {
    console.error("shotgun-egress: SHOTGUN_EGRESS_LISTEN must be <ip>:<port>");
    process.exit(2);
  }
  return [raw.slice(0, at), Number(raw.slice(at + 1))];
})();

const allow = (process.env.SHOTGUN_EGRESS_ALLOW || "")
  .split(",")
  .map((h) => h.trim().toLowerCase())
  .filter(Boolean);

const blocked = new net.BlockList();
blocked.addSubnet("0.0.0.0", 8, "ipv4");
blocked.addSubnet("127.0.0.0", 8, "ipv4");
blocked.addSubnet("169.254.0.0", 16, "ipv4");
blocked.addSubnet("224.0.0.0", 4, "ipv4");
blocked.addAddress("255.255.255.255", "ipv4");
blocked.addAddress("::", "ipv6");
blocked.addAddress("::1", "ipv6");
blocked.addSubnet("fe80::", 10, "ipv6");
blocked.addSubnet("ff00::", 8, "ipv6");
// the proxy's own networks: the sandbox's internal one and podman's default
for (const addrs of Object.values(os.networkInterfaces())) {
  for (const a of addrs || []) {
    if (a.internal) continue;
    const [base, bits] = a.cidr.split("/");
    blocked.addSubnet(base, Number(bits), a.family === "IPv6" ? "ipv6" : "ipv4");
  }
}

function normalize(host) {
  return host.toLowerCase().replace(/^\[|\]$/g, "").replace(/\.$/, "");
}

function allowed(host) {
  return allow.some((pattern) => {
    if (pattern.startsWith("*.")) {
      const suffix = pattern.slice(1); // ".example.com"
      return host.length > suffix.length && host.endsWith(suffix);
    }
    return host === pattern;
  });
}

function forbidden(address) {
  const mapped = address.match(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/i);
  if (mapped) return blocked.check(mapped[1], "ipv4");
  return blocked.check(address, net.isIPv6(address) ? "ipv6" : "ipv4");
}

// Resolves once and connects to the address that passed the check, so a
// second lookup (DNS rebinding) can't swap in a forbidden one.
function resolve(host, cb) {
  if (net.isIP(host)) return cb(forbidden(host) ? "forbidden address" : null, host);
  dns.lookup(host, { all: true, order: "ipv4first" }, (err, addrs) => {
    if (err) return cb(`lookup failed (${err.code})`);
    const ok = addrs.find((a) => !forbidden(a.address));
    if (!ok) return cb("resolves to a forbidden address");
    cb(null, ok.address);
  });
}

function refuse(client, status, why, what) {
  console.log(`deny ${what} (${why})`);
  const body = `shotgun egress: ${what} refused: ${why}\n`;
  client.end(
    `HTTP/1.1 ${status}\r\nContent-Type: text/plain\r\nContent-Length: ${Buffer.byteLength(body)}\r\n` +
      `Connection: close\r\n\r\n${body}`
  );
}

function splice(client, upstream) {
  for (const s of [client, upstream]) {
    s.setTimeout(IDLE_TIMEOUT_MS, () => s.destroy());
    s.on("error", () => {
      client.destroy();
      upstream.destroy();
    });
  }
  client.pipe(upstream);
  upstream.pipe(client);
}

function handle(client, head, rest) {
  const lines = head.split("\r\n");
  const [method, target, version] = lines[0].split(" ");
  if (!method || !target || !/^HTTP\/1\.[01]$/.test(version || "")) {
    return refuse(client, "400 Bad Request", "malformed request line", JSON.stringify(lines[0].slice(0, 80)));
  }

  let host, port;
  if (method === "CONNECT") {
    const m = target.match(/^(\[[^\]]+\]|[^:]+):(\d+)$/);
    if (!m) return refuse(client, "400 Bad Request", "malformed CONNECT target", target);
    host = normalize(m[1]);
    port = Number(m[2]);
  } else {
    let url;
    try {
      url = new URL(target);
    } catch {
      return refuse(client, "400 Bad Request", "not a proxy request", target.slice(0, 80));
    }
    if (url.protocol !== "http:") return refuse(client, "400 Bad Request", "only http:// is forwarded; use CONNECT", url.protocol);
    host = normalize(url.hostname);
    port = Number(url.port || 80);
  }

  const what = `${host}:${port}`;
  if (!PORTS.has(port)) return refuse(client, "403 Forbidden", "port not allowed", what);
  if (!allowed(host)) return refuse(client, "403 Forbidden", "not on the allowlist", what);

  resolve(host, (why, address) => {
    if (why) return refuse(client, "403 Forbidden", why, what);
    const upstream = net.connect({ host: address, port, allowHalfOpen: true });
    upstream.once("error", (err) => {
      if (client.destroyed) return;
      refuse(client, "502 Bad Gateway", `connect failed (${err.code})`, what);
    });
    upstream.once("connect", () => {
      console.log(`allow ${method === "CONNECT" ? "CONNECT" : method} ${what}`);
      if (method === "CONNECT") {
        client.write(`${version} 200 Connection Established\r\n\r\n`);
      } else {
        const url = new URL(target);
        const headers = lines
          .slice(1)
          .filter((l) => l && !/^(proxy-[^:]*|connection|keep-alive)\s*:/i.test(l));
        if (!headers.some((l) => /^host\s*:/i.test(l))) headers.unshift(`Host: ${url.host}`);
        headers.push("Connection: close");
        upstream.write(`${method} ${url.pathname}${url.search} ${version}\r\n${headers.join("\r\n")}\r\n\r\n`);
      }
      if (rest.length) upstream.write(rest);
      splice(client, upstream);
    });
  });
}

// allowHalfOpen: a client may send its request and shut its write side
// (nc, some scripts) before the tunnel is up; the reply must still reach it.
const server = net.createServer({ allowHalfOpen: true }, (client) => {
  let buf = Buffer.alloc(0);
  client.setTimeout(HEAD_TIMEOUT_MS, () => client.destroy());
  client.on("error", () => client.destroy());
  const onData = (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    const end = buf.indexOf("\r\n\r\n");
    if (end < 0) {
      if (buf.length > HEAD_LIMIT) {
        client.removeListener("data", onData);
        refuse(client, "431 Request Header Fields Too Large", "request head too large", "request");
      }
      return;
    }
    client.removeListener("data", onData);
    client.pause();
    client.setTimeout(0);
    handle(client, buf.subarray(0, end).toString("latin1"), buf.subarray(end + 4));
  };
  client.on("data", onData);
});

for (const sig of ["SIGTERM", "SIGINT"]) process.on(sig, () => process.exit(0));

server.listen(listenPort, listenHost, () => {
  console.log(`shotgun-egress: listening on ${listenHost}:${listenPort}; allow ${allow.join(",") || "(nothing)"}`);
});
