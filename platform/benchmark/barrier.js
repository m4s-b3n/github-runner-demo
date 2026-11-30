// Wait for each relay to log completion of all transfers already in flight.
"use strict";
const https = require("node:https");
const fs = require("node:fs");
const { randomBytes } = require("node:crypto");
const [peer, origin, caPath, certPath, keyPath] = process.argv.slice(2);
if (
  ![peer, origin].every((url) =>
    /^https:\/\/[a-z0-9.-]+(?::[0-9]{1,5})?$/.test(url || ""),
  ) ||
  !/^\/[a-zA-Z0-9/_.-]+$/.test(caPath || "") ||
  !!certPath !== !!keyPath ||
  (certPath &&
    ![certPath, keyPath].every((p) => /^\/[a-zA-Z0-9/_.-]+$/.test(p)))
)
  throw new Error("Invalid barrier arguments");
const ca = fs.readFileSync(caPath);
async function barrier(url) {
  const marker = randomBytes(16).toString("hex");
  await new Promise((resolve, reject) => {
    const request = https.get(
      `${url}/__benchmark/barrier`,
      {
        ca,
        ...(certPath
          ? { cert: fs.readFileSync(certPath), key: fs.readFileSync(keyPath) }
          : {}),
        headers: { "x-benchmark-marker": marker },
        timeout: 125000,
        agent: false,
      },
      (response) => {
        let body = "";
        response.setEncoding("utf8");
        response.on("data", (chunk) => {
          body += chunk;
          if (body.length > 1024) request.destroy();
        });
        response.on("end", () => {
          try {
            if (
              response.statusCode !== 200 ||
              JSON.parse(body).marker !== marker
            )
              throw new Error("invalid barrier response");
            resolve();
          } catch (err) {
            reject(err);
          }
        });
      },
    );
    request.on("timeout", () => request.destroy(new Error("barrier timeout")));
    request.on("error", reject);
  });
  return marker;
}
(async () => {
  const peerMarker = await barrier(peer);
  const originMarker = await barrier(origin);
  console.log(JSON.stringify({ peer: peerMarker, origin: originMarker }));
})().catch(() => {
  console.error("Relay quiescence check failed");
  process.exitCode = 1;
});
