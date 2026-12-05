// Drives container/egress-proxy.mjs inside a private network namespace
// (test/shotgun/egress_proxy_test.rb runs it under `unshare -rn`): an
// upstream on 10.9.9.9:80, an address on lo, which the proxy treats as
// neither loopback nor one of its own subnets. Each case connects to the
// proxy, writes raw bytes, and prints one JSON line: what the client got
// back and the raw bytes the upstream received.
import net from "node:net";
import { spawn } from "node:child_process";

const [proxyPath] = process.argv.slice(2);
const UPSTREAM = "10.9.9.9";
const PROXY_PORT = 3128;

let received = [];
const upstream = net.createServer((sock) => {
  const entry = { data: "" };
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
await new Promise((r) => upstream.listen(80, UPSTREAM, r));

const proxy = spawn(process.execPath, [proxyPath], {
  env: { SHOTGUN_EGRESS_LISTEN: `127.0.0.1:${PROXY_PORT}`, SHOTGUN_EGRESS_ALLOW: UPSTREAM },
  stdio: ["ignore", "pipe", "inherit"],
});
let log = "";
proxy.stdout.on("data", (d) => (log += d));
await new Promise((resolve) => {
  const check = () => (log.includes("listening") ? resolve() : setTimeout(check, 20));
  check();
});

function send(raw) {
  return new Promise((resolve) => {
    received = [];
    const c = net.connect(PROXY_PORT, "127.0.0.1", () => c.write(raw));
    let reply = "";
    c.on("data", (d) => (reply += d.toString("latin1")));
    c.on("error", () => {});
    const done = () => setTimeout(() => resolve({ reply, upstream: received.map((e) => e.data) }), 50);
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
proxy.kill();
upstream.close();
process.exit(0);
