// Preloaded into the proxy (node --import) by driver.mjs's name cases: fixed
// DNS answers, so no test ever asks a real resolver, and one fake network
// interface, so "the proxy's own networks" has something in it.
//   STUB_NAMES  JSON {name: [[address, ...], ...]}: one answer per lookup,
//               the last one repeating
import dns from "node:dns";
import net from "node:net";
import os from "node:os";

const names = JSON.parse(process.env.STUB_NAMES);
const lookup = dns.lookup;
dns.lookup = (host, options, cb) => {
  if (net.isIP(host)) return lookup(host, options, cb); // the proxy's own listen address
  const answers = names[host];
  if (!answers) return setImmediate(cb, Object.assign(new Error("not stubbed"), { code: "ENOTFOUND" }));
  const answer = answers.length > 1 ? answers.shift() : answers[0];
  setImmediate(cb, null, answer.map((address) => ({ address, family: net.isIP(address) })));
};
os.networkInterfaces = () => ({ eth0: [{ internal: false, family: "IPv4", cidr: "10.89.0.2/24" }] });
