// Drives container/egress-proxy.mjs inside a private network namespace
// (test/shotgun/egress_proxy_test.rb runs it under `unshare -rn`): an
// upstream on 10.9.9.9:80, an address on lo, which the proxy treats as
// neither loopback nor one of its own subnets. Each case connects to the
// proxy, writes raw bytes, and prints one JSON line: what the client got
// back, the raw bytes the upstream received and the address it got them on.
// A second proxy runs with stub.mjs's DNS answers, for the cases about what
// a name resolves to; it also prints what the proxy logged.
import net from "node:net";
import { spawn } from "node:child_process";

const [proxyPath] = process.argv.slice(2);
const UPSTREAM = "10.9.9.9";
const PROXY_PORT = 3128;

let received = [];
const upstream = net.createServer((sock) => {
  const entry = { data: "", at: sock.localAddress };
  received.push(entry);
  sock.on("data", (d) => {
    entry.data += d.toString("latin1");
    // answer once a whole head is in (no body in these cases)
    if (!entry.answered && entry.data.includes("\r\n\r\n")) {
      entry.answered = true;
      // a moment's grace, so bytes the proxy wrongly forwards after the
      // checked request still arrive here
      setTimeout(() => sock.end("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"), 50);
    }
  });
  sock.on("error", () => {});
});
await new Promise((r) => upstream.listen(80, "0.0.0.0", r));

async function startProxy(port, allow, nodeArgs = [], env = {}) {
  const child = spawn(process.execPath, [...nodeArgs, proxyPath], {
    env: { SHOTGUN_EGRESS_LISTEN: `127.0.0.1:${port}`, SHOTGUN_EGRESS_ALLOW: allow, ...env },
    stdio: ["ignore", "pipe", "inherit"],
  });
  const proxy = { child, log: "" };
  child.stdout.on("data", (d) => (proxy.log += d));
  child.on("exit", (code) => code && process.exit(code)); // a crash fails the run
  await new Promise((resolve) => {
    const check = () => (proxy.log.includes("listening") ? resolve() : setTimeout(check, 20));
    check();
  });
  return proxy;
}
const proxy = await startProxy(PROXY_PORT, UPSTREAM);

function send(raw, port = PROXY_PORT) {
  return new Promise((resolve) => {
    received = [];
    const c = net.connect(port, "127.0.0.1", () => c.write(raw));
    let reply = "";
    c.on("data", (d) => (reply += d.toString("latin1")));
    c.on("error", () => {});
    const done = () => setTimeout(() => resolve({ reply, upstream: received.map((e) => e.data), at: received.map((e) => e.at) }), 50);
    c.on("close", done);
    setTimeout(() => c.destroy(), 3000);
  });
}

const cases = {
  match: `GET http://${UPSTREAM}/a HTTP/1.1\r\nHost: ${UPSTREAM}\r\n\r\n`,
  mismatch: `GET http://${UPSTREAM}/a HTTP/1.1\r\nHost: evil.example\r\n\r\n`,
  pipelined:
    `GET http://${UPSTREAM}/a HTTP/1.1\r\nHost: ${UPSTREAM}\r\n\r\n` +
    `GET http://evil.example/b HTTP/1.1\r\nHost: evil.example\r\n\r\n`,
  body: `POST http://${UPSTREAM}/p HTTP/1.1\r\nHost: ${UPSTREAM}\r\nContent-Length: 5\r\n\r\nhello` +
    `GET http://evil.example/b HTTP/1.1\r\nHost: evil.example\r\n\r\n`,
  chunked: `POST http://${UPSTREAM}/p HTTP/1.1\r\nHost: ${UPSTREAM}\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n`,
};
for (const [name, raw] of Object.entries(cases)) {
  console.log(JSON.stringify({ case: name, ...(await send(raw)) }));
}
proxy.child.kill();

// --- what an allowed name resolves to -----------------------------------

// On lo (egress_proxy_test.rb), so a proxy that let them through would get
// an answer: 10.1.2.3, 10.1.2.4, 100.64.9.9 and the "public" 203.0.113.9.
const PRIVATE = [
  "10.1.2.4", "10.0.0.1", "10.255.255.254", "100.64.0.1", "100.64.9.9", "100.127.255.254",
  "172.16.0.1", "172.31.255.254", "192.168.0.1", "192.168.255.254",
  "fc00::1", "fdff:ffff::1", "::ffff:10.1.2.4", "::ffff:a01:204", "64:ff9b::10.1.2.4",
  "64:ff9b::6440:909", "64:ff9b:1::cb00:7109",
];
const PUBLIC = [
  "203.0.113.9", "9.255.255.254", "11.0.0.1", "100.63.255.254", "100.128.0.1", "172.15.255.254", "172.32.0.1",
  "192.167.255.254", "192.169.0.1", "fbff::1", "64:ff9b::cb00:7109",
];
// refused even when the address itself is an allow entry
const NEVER = [
  "127.0.0.1", "0.0.0.0", "169.254.1.2", "224.0.0.1", "255.255.255.255", "10.89.0.9",
  "::", "::1", "fe80::1", "ff02::1", "::ffff:7f00:1", "64:ff9b::7f00:1", "64:ff9b::a59:9", "64:ff9b:1::7f00:1",
];
const names = {
  "corp.example": [["10.1.2.4"]],
  "opted.example": [["10.1.2.3"]],
  "mixed.example": [["10.1.2.4", "127.0.0.1", "203.0.113.9"]],
  "several.example": [["10.1.2.4", "10.1.2.3"]],
  "both.example": [["127.0.0.1", "10.1.2.4", "100.64.0.1"]],
  "rebind.example": [["203.0.113.9"], ["10.1.2.4"]],
  "opted6.example": [["fd00:9::9"]],
  "zone.example": [["fe80::1%eth0"]],
};
const probes = {};
for (const a of PRIVATE) names[`private-${a.replaceAll(/[:.]/g, "-")}x.test.example`] = [[a]];
for (const a of PUBLIC) names[`public-${a.replaceAll(/[:.]/g, "-")}x.test.example`] = [[a]];
for (const a of NEVER) names[`never-${a.replaceAll(/[:.]/g, "-")}x.test.example`] = [[a]];
const allow = [
  ...Object.keys(names).filter((n) => !n.endsWith(".test.example")), "*.test.example", "*.corp.example",
  "10.1.2.3", "100.64.9.8", "FD00:9:0::9", "*.1.2.4", ...NEVER,
];
names["deep.corp.example"] = [["10.1.2.4"]];
const stub = new URL("stub.mjs", import.meta.url).href;
const named = await startProxy(PROXY_PORT + 1, allow.join(","), ["--import", stub], { STUB_NAMES: JSON.stringify(names) });
const bracket = (h) => (net.isIPv6(h) ? `[${h}]` : h);
async function probe(name, host, connect = false) {
  const h = bracket(host);
  const raw = connect
    ? `CONNECT ${h}:80 HTTP/1.1\r\n\r\nGET / HTTP/1.1\r\n\r\n`
    : `GET http://${h}/ HTTP/1.1\r\nHost: ${h}\r\n\r\n`;
  const before = named.log.length;
  const result = await send(raw, PROXY_PORT + 1);
  console.log(JSON.stringify({ case: name, ...result, log: named.log.slice(before) }));
}
for (const host of Object.keys(names)) await probe(`name ${host}`, host);
await probe("connect corp.example", "corp.example", true);
await probe("connect opted.example", "opted.example", true);
await probe("literal 10.1.2.3", "10.1.2.3");
await probe("literal fd00:9::9", "fd00:9::9");
await probe("literal fd00:9::9 long", "FD00:9:0:0::0009", true);
await probe("literal 10.1.2.4", "10.1.2.4"); // only "*.1.2.4" covers it
for (const a of NEVER) await probe(`never literal ${a}`, a, true);
named.child.kill();
upstream.close();
process.exit(0);
