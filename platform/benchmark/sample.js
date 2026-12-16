// One private containerd daemon, one CRI pull, and no host runtime socket.
"use strict";
const fs = require("node:fs");
const cp = require("node:child_process");
const [image, endpoint, caPath, expectedVersion, architecture] =
  process.argv.slice(2);
if (
  !/^ghcr\.io\/[^@\s]+@sha256:[0-9a-f]{64}$/.test(image || "") ||
  !/^https:\/\/[a-z0-9.-]+(?::[0-9]+)?\/v2(?:\/[a-z0-9._-]+)?$/.test(
    endpoint || "",
  ) ||
  !/^\/(?:work\/[a-z-]+\.crt|benchmark-ca\/ca\.crt)$/.test(caPath || "") ||
  !/^[0-9]+\.[0-9]+\.[0-9]+/.test(expectedVersion || "") ||
  !["amd64", "arm64"].includes(architecture)
)
  throw new Error("Invalid sample arguments");
const dir = "/work";
const archDir =
  architecture === "amd64" ? "x86_64-linux-gnu" : "aarch64-linux-gnu";
const loaders =
  architecture === "amd64"
    ? [
        "/node-lib64/ld-linux-x86-64.so.2",
        "/node-lib/x86_64-linux-gnu/ld-linux-x86-64.so.2",
      ]
    : [
        "/node-lib/ld-linux-aarch64.so.1",
        "/node-lib/aarch64-linux-gnu/ld-linux-aarch64.so.1",
      ];
const loader = loaders.find(fs.existsSync);
const libraryPath = `/node-lib/${archDir}:/node-usr-lib/${archDir}:/node-lib:/node-usr-lib`;
const containerdCommand = loader || "/node-bin/containerd";
const containerdPrefix = loader
  ? ["--library-path", libraryPath, "/node-bin/containerd"]
  : [];
const runContainerd = (...args) =>
  cp
    .execFileSync(containerdCommand, [...containerdPrefix, ...args], {
      encoding: "utf8",
      timeout: 30000,
    })
    .trim();
const reported = runContainerd("--version");
const actualVersion = reported.match(/(?:^|\s)v?(\d+\.\d+\.\d+)/)?.[1];
if (
  !actualVersion ||
  actualVersion !== expectedVersion.match(/^\d+\.\d+\.\d+/)[0]
)
  throw new Error("Host containerd version differs from node runtime profile");
for (const name of ["root", "state", "tmp", "nri"]) {
  const path = `${dir}/${name}`;
  if (fs.existsSync(path) && fs.readdirSync(path).length)
    throw new Error("Runtime directory is not empty");
  fs.mkdirSync(path, { recursive: true });
}
fs.mkdirSync(`${dir}/certs.d/ghcr.io`, { recursive: true });
for (const path of ["/benchmark-client/tls.crt", "/benchmark-client/tls.key"])
  if (!fs.existsSync(path))
    throw new Error("Missing receiver client certificate");
const hosts = `server = "${endpoint}"\ncapabilities = ["pull", "resolve"]\noverride_path = true\nca = "${caPath}"\nclient = [["/benchmark-client/tls.crt", "/benchmark-client/tls.key"]]\n`;
fs.writeFileSync(`${dir}/certs.d/ghcr.io/hosts.toml`, hosts);
const major = Number(actualVersion.split(".")[0]);
const section =
  major >= 2 ? "io.containerd.cri.v1.images" : "io.containerd.grpc.v1.cri";
const runtimeSection =
  major >= 2 ? "io.containerd.cri.v1.runtime" : "io.containerd.grpc.v1.cri";
// containerd 2 also hard-codes /run/containerd (a private emptyDir in the receiver
// Pod) and fails CRI startup if it cannot create the CNI directory on the read-only root.
// Pull concurrency deliberately keeps the host binary's defaults, matching the
// AKS node runtime that ARC jobs use; the gate rejects any pull-tuning override.
const config = `version = ${major >= 2 ? 3 : 2}
root = "/work/root"
state = "/work/state"
[grpc]
  address = "/work/containerd.sock"
[plugins."io.containerd.nri.v1.nri"]
  socket_path = "/work/nri/nri.sock"
[plugins."${runtimeSection}".cni]
  conf_dir = "/work/cni"
[plugins."${section}".registry]
  config_path = "/work/certs.d"
`;
fs.writeFileSync(`${dir}/config.toml`, config);
const trust = [
  fs.readFileSync("/etc/ssl/certs/ca-certificates.crt"),
  fs.readFileSync(caPath),
];
fs.writeFileSync(`${dir}/trust.pem`, Buffer.concat(trust));
const env = {
  ...process.env,
  SSL_CERT_FILE: `${dir}/trust.pem`,
  TMPDIR: `${dir}/tmp`,
  PATH: `/node-bin:${process.env.PATH}`,
};
const log = fs.openSync(`${dir}/containerd.log`, "w", 0o600);
const daemon = cp.spawn(
  containerdCommand,
  [...containerdPrefix, "--config", `${dir}/config.toml`],
  { env, stdio: ["ignore", log, log] },
);
const crictlPath = `/benchmark-tools/crictl-${architecture}`;
const cri = (...args) =>
  cp.execFileSync(
    crictlPath,
    [
      "--runtime-endpoint",
      "unix:///work/containerd.sock",
      "--image-endpoint",
      "unix:///work/containerd.sock",
      ...args,
    ],
    {
      encoding: "utf8",
      timeout: 1800000,
      stdio: ["ignore", "pipe", "pipe"],
      env,
    },
  );
function waitReady() {
  const start = Date.now();
  while (Date.now() - start < 30000) {
    try {
      cri("info");
      return;
    } catch {
      cp.execFileSync("sleep", ["1"]);
    }
  }
  throw new Error("Private containerd CRI did not become ready");
}
let stage = "cri-ready";
try {
  waitReady();
  stage = "empty-store";
  if (cri("images", "-q").trim())
    throw new Error("Private runtime image store is not empty");
  stage = "pull";
  const started = new Date().toISOString();
  const before = process.hrtime.bigint();
  cri("pull", image);
  const elapsed = Number(process.hrtime.bigint() - before) / 1e9;
  const ended = new Date().toISOString();
  if (!(elapsed > 0) || !cri("images", "-q").trim())
    throw new Error("CRI pull produced no image");
  console.log(
    JSON.stringify({
      started,
      ended,
      pull_seconds: elapsed,
      runtime_version: reported,
      runtime_cache_empty: true,
      image,
      endpoint,
      crictl_version: cri("--version"),
      containerd_binary_sha256: cp
        .execFileSync("sha256sum", ["/node-bin/containerd"], {
          encoding: "utf8",
        })
        .split(/\s+/)[0],
      crictl_binary_sha256: cp
        .execFileSync("sha256sum", [crictlPath], { encoding: "utf8" })
        .split(/\s+/)[0],
      containerd_config: config,
      registry_hosts: hosts,
      boundary: "cri-pull-complete",
      max_parallel_pulls: 1,
    }),
  );
} catch {
  // Do not leak signed blob URLs or registry credentials from runtime errors.
  console.error(`Private CRI sample failed at ${stage}.`);
  process.exitCode = 1;
} finally {
  daemon.kill("SIGTERM");
  fs.closeSync(log);
}
