// TLS registry relay. Log only completed registry blob response bytes; never
// log authorization, query strings, or signed redirect URLs.
"use strict";

const https = require("node:https");
const fs = require("node:fs");
const { pipeline } = require("node:stream");
const { randomUUID, createHash, X509Certificate } = require("node:crypto");
const net = require("node:net");
const tls = require("node:tls");

const required = (name) => {
  if (!process.env[name]) throw new Error(`Missing ${name}`);
  return process.env[name];
};
const upstream = new URL(required("METER_UPSTREAM"));
if (
  upstream.protocol !== "https:" ||
  upstream.username ||
  upstream.password ||
  upstream.pathname !== "/" ||
  upstream.search ||
  upstream.hash
) {
  throw new Error(
    "METER_UPSTREAM must be an HTTPS origin without credentials or path",
  );
}
const port = Number(process.env.METER_LISTEN_PORT ?? 8443);
const bind = process.env.METER_BIND || "0.0.0.0";
if (!Number.isInteger(port) || port < 0 || port > 65535 || !net.isIP(bind))
  throw new Error("Invalid meter bind address or port");
const upstreamCA = process.env.METER_UPSTREAM_CA;
const upstreamCert = process.env.METER_UPSTREAM_CLIENT_CERT;
const upstreamKey = process.env.METER_UPSTREAM_CLIENT_KEY;
if (!!upstreamCert !== !!upstreamKey)
  throw new Error("Incomplete upstream client certificate");
const clientCAs = (process.env.METER_CLIENT_CA_FILES || "")
  .split(",")
  .filter(Boolean);
const identitySpec = process.env.METER_CLIENT_IDENTITIES || "";
if (!!clientCAs.length !== !!identitySpec)
  throw new Error("Incomplete client authentication configuration");
const identities = identitySpec
  ? identitySpec.split(",").map((item) => {
      const match = /^([a-z][a-z0-9-]*)=(\/[a-zA-Z0-9/_.-]+)$/.exec(item);
      if (!match) throw new Error("Invalid client identity configuration");
      return { name: match[1], path: match[2] };
    })
  : [];
if (new Set(identities.map((item) => item.name)).size !== identities.length)
  throw new Error("Duplicate client identity");
const tokenEnabled = process.env.METER_TOKEN_ENABLED === "true";
if (
  process.env.METER_TOKEN_ENABLED &&
  !["true", "false"].includes(process.env.METER_TOKEN_ENABLED)
)
  throw new Error("Invalid token configuration");
if (tokenEnabled && upstream.hostname !== "ghcr.io")
  throw new Error("Token relay requires GHCR upstream");
const tokenRealm = process.env.METER_TOKEN_REALM;
if (tokenRealm) {
  const realm = new URL(tokenRealm);
  if (
    !tokenEnabled ||
    realm.protocol !== "https:" ||
    !/^origin-meter\.[a-z0-9.-]+\.svc$/.test(realm.hostname) ||
    realm.port ||
    realm.username ||
    realm.password ||
    realm.pathname !== "/token" ||
    realm.search ||
    realm.hash
  )
    throw new Error("Invalid benchmark token realm");
}
const prefix = process.env.METER_PREFIX || "";
if (prefix && !/^\/[a-z0-9]+(?:[._-][a-z0-9]+)*$/.test(prefix)) {
  throw new Error("METER_PREFIX must be a single registry project component");
}
const allowedRedirects = new Set(
  (process.env.METER_REDIRECT_HOSTS || "pkg-containers.githubusercontent.com")
    .split(",")
    .filter(Boolean),
);
function serverCredentials() {
  return {
    key: fs.readFileSync(required("METER_TLS_KEY")),
    cert: fs.readFileSync(required("METER_TLS_CERT")),
    ...(clientCAs.length
      ? { ca: clientCAs.map((path) => fs.readFileSync(path)) }
      : {}),
  };
}
function clientIdentity(req) {
  if (!clientCAs.length) return undefined;
  for (const path of clientCAs) fs.readFileSync(path);
  if (!req.client.authorized) throw new Error("Unauthorized client");
  const cert = req.socket.getPeerCertificate();
  if (!cert.raw) throw new Error("Missing client certificate");
  const matches = identities.filter((item) => {
    const expected = new X509Certificate(fs.readFileSync(item.path));
    return expected.raw.equals(cert.raw);
  });
  if (matches.length !== 1) throw new Error("Unrecognized client certificate");
  return matches[0].name;
}
let active = 0;
const barriers = new Set();
function flushBarriers() {
  if (active !== 0) return;
  for (const barrier of barriers) barrier();
}
const digestPattern = /^sha256:[0-9a-f]{64}$/;
const mediaTypes = new Set([
  "application/vnd.oci.image.index.v1+json",
  "application/vnd.docker.distribution.manifest.list.v2+json",
  "application/vnd.oci.image.manifest.v1+json",
  "application/vnd.docker.distribution.manifest.v2+json",
]);
function parseManifest(chunks, path, headers) {
  const content = Buffer.concat(chunks);
  const doc = JSON.parse(content.toString("utf8"));
  if (doc.schemaVersion !== 2) throw new Error("not an OCI image manifest");
  const mediaType =
    doc.mediaType || String(headers["content-type"] || "").split(";")[0];
  if (!mediaTypes.has(mediaType))
    throw new Error("unsupported manifest media type");
  const digest = `sha256:${createHash("sha256").update(content).digest("hex")}`;
  const requested = path.split("/").pop();
  if (
    (digestPattern.test(requested) && requested !== digest) ||
    (headers["docker-content-digest"] &&
      headers["docker-content-digest"] !== digest)
  )
    throw new Error("manifest digest mismatch");
  const isIndex =
    mediaType.includes("index") || mediaType.includes("manifest.list");
  if (isIndex) {
    if (!Array.isArray(doc.manifests)) throw new Error("invalid image index");
    const children = doc.manifests.map((item) => item.digest);
    if (!children.every((d) => digestPattern.test(d)))
      throw new Error("invalid child digest");
    return { kind: "index", digest, media_type: mediaType, children };
  }
  if (!Array.isArray(doc.layers) || !digestPattern.test(doc.config?.digest))
    throw new Error("invalid image manifest");
  const layers = doc.layers.map((item) => item.digest);
  if (!layers.every((d) => digestPattern.test(d)))
    throw new Error("invalid layer digest");
  return {
    kind: "manifest",
    digest,
    media_type: mediaType,
    config: doc.config.digest,
    layers,
  };
}
const server = https.createServer(
  {
    ...serverCredentials(),
    minVersion: "TLSv1.2",
    requestCert: !!clientCAs.length,
    rejectUnauthorized: !!clientCAs.length,
    SNICallback: (_name, callback) => {
      try {
        callback(null, tls.createSecureContext(serverCredentials()));
      } catch {
        callback(new Error("TLS credentials unavailable"));
      }
    },
  },
  (req, res) => {
    let identity;
    try {
      identity = clientIdentity(req);
    } catch {
      res.writeHead(403).end();
      return;
    }
    const clientCertSHA = identity
      ? createHash("sha256")
          .update(req.socket.getPeerCertificate().raw)
          .digest("hex")
      : undefined;
    if (req.method === "GET" && req.url === "/__benchmark/barrier") {
      const marker = req.headers["x-benchmark-marker"];
      if (typeof marker !== "string" || !/^[0-9a-f]{32}$/.test(marker)) {
        res.writeHead(400).end();
        return;
      }
      let timer;
      const ready = () => {
        clearTimeout(timer);
        barriers.delete(ready);
        console.log(JSON.stringify({ event: "barrier", marker, active: 0 }));
        res
          .writeHead(200, { "content-type": "application/json" })
          .end(JSON.stringify({ marker }));
      };
      barriers.add(ready);
      timer = setTimeout(() => {
        barriers.delete(ready);
        res.writeHead(503).end();
      }, 120000);
      res.on("close", () => {
        clearTimeout(timer);
        barriers.delete(ready);
      });
      flushBarriers();
      return;
    }
    const id = randomUUID();
    const started = new Date().toISOString();
    let url;
    try {
      url = new URL(req.url, upstream);
    } catch {
      res.writeHead(400).end();
      return;
    }
    const token =
      tokenEnabled && req.method === "GET" && url.pathname === "/token";
    const params = url.searchParams;
    if (
      token &&
      (params.getAll("service").length !== 1 ||
        params.get("service") !== "ghcr.io" ||
        params.getAll("scope").length !== 1 ||
        !/^repository:[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*(?:\/[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*)+:pull$/.test(
          params.get("scope") || "",
        ) ||
        [...params.keys()].some((key) => !["service", "scope"].includes(key)))
    ) {
      res.writeHead(400).end();
      return;
    }
    if (
      !["GET", "HEAD"].includes(req.method) ||
      url.origin !== upstream.origin ||
      (!token && !/^\/v2(?:\/|$)/.test(url.pathname))
    ) {
      res.writeHead(400).end();
      return;
    }
    const path = url.pathname;
    if (!token) url.pathname = path.replace(/^\/v2(?=\/|$)/, `/v2${prefix}`);
    const blob = /^\/v2\/.+\/blobs\/sha256:[0-9a-f]{64}$/.test(path);
    active++;
    console.log(
      JSON.stringify({
        event: "start",
        id,
        started,
        client: req.socket.remoteAddress?.replace(/^::ffff:/, ""),
        ...(identity
          ? { client_identity: identity, client_cert_sha256: clientCertSHA }
          : {}),
        method: req.method,
        path,
        blob,
      }),
    );
    let redirects = 0;
    const headers = {};
    for (const h of token
      ? ["accept", "user-agent"]
      : ["accept", "authorization", "range", "user-agent"]) {
      if (req.headers[h] !== undefined) headers[h] = req.headers[h];
    }
    let settled = false;
    const log = (status, bytes, complete, error, manifest, response) => {
      if (settled) return;
      settled = true;
      console.log(
        JSON.stringify({
          id,
          started,
          completed: new Date().toISOString(),
          client: req.socket.remoteAddress?.replace(/^::ffff:/, ""),
          ...(identity
            ? { client_identity: identity, client_cert_sha256: clientCertSHA }
            : {}),
          method: req.method,
          path,
          blob,
          status,
          body_bytes: bytes,
          complete,
          redirects,
          ...(manifest?.oci
            ? {
                oci: manifest.oci,
                manifest_layers: manifest.oci.layers || [],
                manifest_valid: true,
              }
            : {}),
          ...(manifest?.invalid ? { manifest_valid: false } : {}),
          ...(response || {}),
          ...(error ? { error } : {}),
        }),
      );
      active--;
      flushBarriers();
    };
    function fetch(target, remaining, sendAuthorization) {
      const requestHeaders = { ...headers };
      if (!sendAuthorization) delete requestHeaders.authorization;
      const options = {
        method: req.method,
        headers: requestHeaders,
        timeout: 120000,
        rejectUnauthorized: true,
        agent: false,
      };
      // A private upstream CA applies only to the initial origin. Redirects use
      // the standard public trust store, not the private registry trust anchor.
      if (target.origin === upstream.origin) {
        try {
          if (upstreamCA) options.ca = fs.readFileSync(upstreamCA);
          if (upstreamCert) {
            options.cert = fs.readFileSync(upstreamCert);
            options.key = fs.readFileSync(upstreamKey);
          }
        } catch {
          log(0, 0, false, "upstream_tls_unavailable");
          res.writeHead(502).end();
          return;
        }
      }
      let outgoing;
      try {
        outgoing = https.request(target, options, (incoming) => {
          if ([301, 302, 303, 307, 308].includes(incoming.statusCode)) {
            let next;
            try {
              next = new URL(incoming.headers.location, target);
            } catch {
              next = null;
            }
            incoming.resume();
            const allowed =
              next &&
              (allowedRedirects.has(next.host) ||
                ((!next.port || next.port === "443") &&
                  allowedRedirects.has(next.hostname)));
            if (
              !remaining ||
              !next ||
              next.protocol !== "https:" ||
              next.username ||
              next.password ||
              !allowed
            ) {
              log(incoming.statusCode, 0, false, "redirect_rejected");
              res.writeHead(502).end();
              return;
            }
            redirects++;
            fetch(next, remaining - 1, false);
            return;
          }
          const responseHeaders = {};
          for (const h of [
            "content-type",
            "content-length",
            "content-range",
            "docker-content-digest",
            "docker-distribution-api-version",
            "www-authenticate",
            "etag",
            "accept-ranges",
          ]) {
            if (incoming.headers[h] !== undefined)
              responseHeaders[h] = incoming.headers[h];
          }
          if (
            tokenRealm &&
            identity === "receiver" &&
            incoming.statusCode === 401
          ) {
            const challenge = responseHeaders["www-authenticate"];
            if (
              typeof challenge !== "string" ||
              !/^Bearer\s+realm="https:\/\/ghcr\.io\/token",/i.test(challenge)
            ) {
              incoming.resume();
              log(401, 0, false, "invalid_token_challenge");
              res.writeHead(502).end();
              return;
            }
            responseHeaders["www-authenticate"] = challenge.replace(
              /realm="https:\/\/ghcr\.io\/token"/i,
              `realm="${tokenRealm}"`,
            );
          }
          res.writeHead(incoming.statusCode, responseHeaders);
          let bytes = 0;
          const isManifest =
            req.method === "GET" &&
            incoming.statusCode === 200 &&
            /^\/v2\/.+\/manifests\/[^/]+$/.test(path);
          const candidateBlob =
            req.method === "GET" && incoming.statusCode === 200 && blob;
          let manifestBytes = 0;
          let candidate = isManifest || candidateBlob;
          let firstContent = true;
          const manifestChunks = [];
          incoming.on("data", (chunk) => {
            bytes += chunk.length;
            if (candidateBlob && firstContent) {
              const first = chunk.toString("utf8").trimStart();
              if (first) {
                candidate = first.startsWith("{");
                firstContent = false;
              }
            }
            if (candidate && manifestBytes <= 8388608) {
              manifestBytes += chunk.length;
              if (manifestBytes <= 8388608) manifestChunks.push(chunk);
            }
          });
          pipeline(incoming, res, (err) => {
            let manifest;
            if (
              isManifest ||
              (candidateBlob && candidate && manifestBytes <= 8388608)
            ) {
              try {
                if (manifestBytes > 8388608)
                  throw new Error("manifest too large");
                manifest = {
                  oci: parseManifest(manifestChunks, path, incoming.headers),
                };
              } catch {
                if (isManifest) manifest = { invalid: true };
              }
            }
            const range = incoming.headers["content-range"];
            const length = incoming.headers["content-length"];
            const response = {
              ...(range && /^bytes \d+-\d+\/\d+$/.test(range)
                ? { content_range: range }
                : {}),
              ...(length &&
              /^\d+$/.test(length) &&
              Number.isSafeInteger(Number(length))
                ? { content_length: Number(length) }
                : {}),
            };
            log(
              incoming.statusCode,
              bytes,
              !err && incoming.complete,
              err ? "stream_incomplete" : undefined,
              manifest,
              response,
            );
          });
        });
      } catch {
        log(0, 0, false, "upstream_tls_unavailable");
        if (!res.headersSent) res.writeHead(502);
        res.end();
        return;
      }
      outgoing.on("timeout", () => outgoing.destroy(new Error("timeout")));
      outgoing.on("error", () => {
        log(0, 0, false, "upstream_error");
        if (!res.headersSent) res.writeHead(502);
        res.end();
      });
      req.on("aborted", () => outgoing.destroy());
      outgoing.end();
    }
    fetch(url, 5, true);
  },
);
// Non-SNI clients use the default context; projected Secret updates are atomic.
setInterval(() => {
  try {
    server.setSecureContext(serverCredentials());
  } catch {
    console.error("TLS credentials unavailable");
  }
}, 1000).unref();
server.listen(port, bind, () =>
  console.log(
    JSON.stringify({
      event: "ready",
      address: bind,
      port: server.address().port,
    }),
  ),
);
