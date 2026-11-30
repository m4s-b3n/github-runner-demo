// Classify measured blob bodies using verified OCI descriptors, never sizes.
"use strict";
const fs = require("node:fs");
const sha = /^sha256:[0-9a-f]{64}$/;
const blobPath = /^\/v2\/.+\/blobs\/(sha256:[0-9a-f]{64})$/;
const manifestPath = /^\/v2\/.+\/manifests\/[^/]+$/;
const mediaTypes = new Set([
  "application/vnd.oci.image.index.v1+json",
  "application/vnd.docker.distribution.manifest.list.v2+json",
  "application/vnd.oci.image.manifest.v1+json",
  "application/vnd.docker.distribution.manifest.v2+json",
]);
function analyze(root, logs) {
  if (
    !sha.test(root || "") ||
    !logs ||
    !Array.isArray(logs.origin) ||
    !Array.isArray(logs.peer)
  )
    throw new Error("Invalid image digest or request logs");
  const records = [...logs.origin, ...logs.peer];
  const graph = new Map();
  for (const r of records) {
    if (
      !r ||
      !["GET", "HEAD"].includes(r.method) ||
      typeof r.path !== "string" ||
      typeof r.blob !== "boolean" ||
      r.blob !== blobPath.test(r.path) ||
      r.complete !== true ||
      r.error ||
      !Number.isSafeInteger(r.status) ||
      r.status < 100 ||
      r.status > 599 ||
      !Number.isSafeInteger(r.body_bytes) ||
      r.body_bytes < 0
    )
      throw new Error("Incomplete or invalid request telemetry");
    if (r.method === "GET" && [200, 206].includes(r.status)) {
      if (r.content_length !== undefined && r.content_length !== r.body_bytes)
        throw new Error("Response body length does not match telemetry");
      if (r.status === 206) {
        const match = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(r.content_range || "");
        if (
          !match ||
          !match.slice(1).every((n) => Number.isSafeInteger(Number(n))) ||
          Number(match[1]) > Number(match[2]) ||
          Number(match[2]) >= Number(match[3]) ||
          Number(match[2]) - Number(match[1]) + 1 !== r.body_bytes
        )
          throw new Error("Invalid partial-response telemetry");
      }
    }
    if (
      r.method === "GET" &&
      r.status === 200 &&
      manifestPath.test(r.path) &&
      r.manifest_valid !== true
    )
      throw new Error("Missing or invalid manifest evidence");
    if (!r.oci) continue;
    const m = r.oci;
    if (
      r.method !== "GET" ||
      r.status !== 200 ||
      r.manifest_valid !== true ||
      !sha.test(m.digest || "") ||
      !mediaTypes.has(m.media_type) ||
      !["index", "manifest"].includes(m.kind)
    )
      throw new Error("Invalid manifest evidence");
    const ref = r.path.split("/").pop();
    if (sha.test(ref) && ref !== m.digest)
      throw new Error("Manifest digest does not match request");
    const indexType =
      m.media_type.includes("index") || m.media_type.includes("manifest.list");
    if ((m.kind === "index") !== indexType)
      throw new Error("Manifest kind and media type disagree");
    if (m.kind === "index") {
      if (!Array.isArray(m.children) || !m.children.every((d) => sha.test(d)))
        throw new Error("Invalid index descriptors");
    } else if (
      !sha.test(m.config || "") ||
      !Array.isArray(m.layers) ||
      !m.layers.every((d) => sha.test(d))
    )
      throw new Error("Invalid layer descriptors");
    const previous = graph.get(m.digest);
    if (previous && JSON.stringify(previous) !== JSON.stringify(m))
      throw new Error("Conflicting descriptors for one manifest");
    graph.set(m.digest, m);
  }
  if (!graph.has(root)) throw new Error("Root manifest was not captured");
  const reachable = new Set();
  const layers = new Set();
  const configs = new Set();
  const todo = [root];
  while (todo.length) {
    const digest = todo.pop();
    if (reachable.has(digest)) continue;
    reachable.add(digest);
    const m = graph.get(digest);
    if (!m) continue; // An indexed platform need not have been fetched.
    if (m.kind === "index") todo.push(...m.children);
    else {
      configs.add(m.config);
      for (const layer of m.layers) layers.add(layer);
    }
  }
  for (const digest of graph.keys())
    if (!reachable.has(digest))
      throw new Error("Observed manifest is outside the pinned image graph");
  for (const digest of layers)
    if (configs.has(digest) || reachable.has(digest))
      throw new Error("Ambiguous OCI descriptor roles");
  for (const digest of configs)
    if (reachable.has(digest))
      throw new Error("Ambiguous OCI descriptor roles");
  function count(entries) {
    let bytes = 0;
    for (const r of entries) {
      if (r.method !== "GET" || !r.blob || ![200, 206].includes(r.status))
        continue;
      const digest = r.path.match(blobPath)[1];
      if (layers.has(digest)) {
        bytes += r.body_bytes;
        if (!Number.isSafeInteger(bytes) || bytes > 900719925474099)
          throw new Error("Layer byte total exceeds the gate limit");
      } else if (configs.has(digest)) {
        continue;
      } else if (reachable.has(digest) && graph.has(digest)) {
        continue;
      } else {
        throw new Error("Fetched blob is absent from the verified image graph");
      }
    }
    return bytes;
  }
  return {
    upstream_layer_bytes: count(logs.origin),
    peer_layer_bytes: count(logs.peer),
    root_digest: root,
    manifest_digests: [...graph.keys()].sort(),
    layer_digests: [...layers].sort(),
    config_digests: [...configs].sort(),
  };
}
if (require.main === module) {
  try {
    console.log(
      JSON.stringify(
        analyze(process.argv[2], JSON.parse(fs.readFileSync(0, "utf8"))),
      ),
    );
  } catch (err) {
    console.error(`FAIL: ${err.message}`);
    process.exitCode = 1;
  }
}
module.exports = { analyze };
