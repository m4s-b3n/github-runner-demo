// Pair all relay start/completion events and reject foreign or lost transfers.
"use strict";
const fs = require("node:fs");
function validate(records, marker, allowed) {
  if (
    !Array.isArray(records) ||
    !/^[0-9a-f]{32}$/.test(marker || "") ||
    !Array.isArray(allowed)
  )
    throw new Error("Invalid meter window");
  const starts = new Map(),
    ends = new Map();
  let barriers = 0;
  for (const r of records) {
    if (!r || typeof r !== "object") throw new Error("Invalid meter event");
    if (r.event === "barrier") {
      if (r.marker !== marker || r.active !== 0)
        throw new Error("Unexpected meter barrier");
      barriers++;
      continue;
    }
    if (r.event && r.event !== "start")
      throw new Error("Unexpected meter event");
    if (
      typeof r.id !== "string" ||
      !allowed.includes(r.client_identity) ||
      !/^[0-9a-f]{64}$/.test(r.client_cert_sha256 || "") ||
      typeof r.client !== "string" ||
      !["GET", "HEAD"].includes(r.method) ||
      typeof r.path !== "string" ||
      typeof r.blob !== "boolean"
    )
      throw new Error("Unexpected client or invalid meter event");
    const target = r.event === "start" ? starts : ends;
    if (target.has(r.id)) throw new Error("Duplicate meter request event");
    target.set(r.id, r);
  }
  if (barriers !== 1 || starts.size !== ends.size)
    throw new Error("Missing barrier or incomplete meter request");
  for (const [id, start] of starts) {
    const end = ends.get(id);
    if (
      !end ||
      end.complete !== true ||
      end.error ||
      !Number.isSafeInteger(end.status) ||
      end.status < 100 ||
      end.status > 599 ||
      !Number.isSafeInteger(end.body_bytes) ||
      end.body_bytes < 0 ||
      [
        "client",
        "client_identity",
        "client_cert_sha256",
        "method",
        "path",
        "blob",
        "started",
      ].some((k) => start[k] !== end[k])
    )
      throw new Error("Incomplete or inconsistent meter request");
  }
  return [...ends.values()];
}
if (require.main === module) {
  try {
    const data = JSON.parse(fs.readFileSync(0, "utf8"));
    console.log(
      JSON.stringify(validate(data.records, data.marker, data.allowed)),
    );
  } catch (err) {
    console.error(`FAIL: ${err.message}`);
    process.exitCode = 1;
  }
}
module.exports = { validate };
