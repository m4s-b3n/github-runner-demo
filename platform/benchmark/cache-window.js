// Verify every cache artifact request against the peer relay's completed log.
"use strict";
const fs = require("node:fs");
function validate(peerIP, nginx, peer) {
  if (
    typeof peerIP !== "string" ||
    !peerIP ||
    !Array.isArray(nginx) ||
    !Array.isArray(peer)
  )
    throw new Error("Invalid cache telemetry");
  const registry = (path) =>
    typeof path === "string" && /^\/v2(?:\/|$)/.test(path);
  const cacheRequests = nginx.filter((r) => {
    if (
      !r ||
      typeof r.uri !== "string" ||
      typeof r.peer !== "string" ||
      typeof r.method !== "string" ||
      !Number.isSafeInteger(r.status) ||
      !Number.isSafeInteger(r.bytes) ||
      r.bytes < 0 ||
      typeof r.cache !== "string"
    )
      throw new Error("Invalid cache access record");
    return registry(r.uri);
  });
  if (cacheRequests.some((r) => r.peer !== peerIP))
    throw new Error("Unexpected cache artifact client");
  if (peer.some((r) => !r || !registry(r.path)))
    throw new Error("Invalid peer request record");
  const delivered = peer;
  if (delivered.some((r) => r.complete !== true || r.error))
    throw new Error("Incomplete peer response");
  const key = (method, path, status, bytes) => {
    if (
      !["GET", "HEAD"].includes(method) ||
      !registry(path) ||
      !Number.isSafeInteger(status) ||
      status < 100 ||
      status > 599 ||
      !Number.isSafeInteger(bytes) ||
      bytes < 0
    )
      throw new Error("Invalid registry request record");
    return JSON.stringify([method, path, status, bytes]);
  };
  const cache = cacheRequests
    .map((r) => key(r.method, r.uri, r.status, r.bytes))
    .sort();
  const relay = delivered
    .map((r) => key(r.method, r.path, r.status, r.body_bytes))
    .sort();
  if (JSON.stringify(cache) !== JSON.stringify(relay))
    throw new Error("Cache and peer request logs differ or are incomplete");
  return { requests: relay.length };
}
if (require.main === module) {
  try {
    const data = JSON.parse(fs.readFileSync(0, "utf8"));
    console.log(
      JSON.stringify(validate(process.argv[2], data.cache, data.peer)),
    );
  } catch (err) {
    console.error(`FAIL: ${err.message}`);
    process.exitCode = 1;
  }
}
module.exports = { validate };
