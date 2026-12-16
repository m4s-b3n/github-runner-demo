// In-cluster benchmark, result server and offline evidence evaluator.
"use strict";
const fs = require("node:fs");
const path = require("node:path");
const http = require("node:http");
const https = require("node:https");
const crypto = require("node:crypto");
const cp = require("node:child_process");
const { analyze } = require("./analyze");
const meterWindow = require("./meter-window");
const cacheWindow = require("./cache-window");

const IMAGE =
  "ghcr.io/super-linter/super-linter@sha256:7620fb6f07a1908b0642d9ddc4f49da7d9f2b9497bcafee4d3d151d1e5567c0b";
const CRICTL = {
  amd64: {
    archive: "67c983ee8a6bbce73d39a186e633c5fe4f8a70e62171ac3bd92a9c1b2c601670",
    binary: "8329d8bca6d1ca8357ec2ee45495002e2b5676945bafb1480853ab763dbc26b4",
  },
  arm64: {
    archive: "c9dfdf9ebc353a0027c88622206a5e90ee6f0e78cfabf1a9ef4dc575298fd555",
    binary: "9211ea896a017ed760b2478d019d51799e800016e0e597109e48632665cc10f2",
  },
};
const digest = (value) =>
  crypto.createHash("sha256").update(value).digest("hex");
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const fail = (message) => {
  throw new Error(message);
};
const assert = (condition, message) => {
  if (!condition) fail(message);
};
const safeNumber = (n) =>
  Number.isSafeInteger(n) && n >= 0 && n <= 900719925474099;
const stats = (values) => {
  const sorted = [...values].sort((a, b) => a - b);
  const middle = Math.floor(sorted.length / 2);
  return {
    median:
      sorted.length % 2
        ? sorted[middle]
        : (sorted[middle - 1] + sorted[middle]) / 2,
    p95: sorted[Math.ceil(sorted.length * 0.95) - 1],
  };
};

// Informational split of one pull into layer transfer and the time after the
// last layer byte (decompression/snapshot commit). Transfer uses only the
// serving meter's clock; the tail compares it with the receiver clock, so it
// is approximate. Never used by the gate; null without parseable timestamps.
function pullTiming(pull, served) {
  const blobs = served.filter(
    (r) => r.method === "GET" && r.blob && [200, 206].includes(r.status),
  );
  const first = Math.min(...blobs.map((r) => Date.parse(r.started)));
  const last = Math.max(...blobs.map((r) => Date.parse(r.completed)));
  const ended = Date.parse(pull?.ended);
  if (!blobs.length || ![first, last, ended].every(Number.isFinite))
    return null;
  return {
    layer_transfer_seconds: (last - first) / 1000,
    after_last_byte_seconds: (ended - last) / 1000,
  };
}

function evaluate(measurements, readEvidence, allowKind = false) {
  assert(
    /^benchmark-[0-9]+-[0-9a-f]{8}$/.test(measurements?.run || "") &&
      /^[0-9a-f]{40}$/.test(measurements?.deployment_commit || ""),
    "Missing run or deployment identity",
  );
  assert(
    measurements &&
      (measurements.platform === "aks" ||
        (allowKind && measurements.platform === "kind")),
    "AKS evidence required; kind is fixture only",
  );
  assert(
    /^ghcr\.io\/[^@\s]+@sha256:[0-9a-f]{64}$/.test(measurements.image || ""),
    "Image must be pinned",
  );
  if (measurements.platform === "aks") {
    assert(
      measurements.image === IMAGE,
      "AKS acceptance requires Super-Linter v9",
    );
    assert(
      measurements.tag_verification === "verified" &&
        measurements.tag_digest === IMAGE.split("@")[1],
      "Missing or mismatched Super-Linter v9 tag verification",
    );
  }
  assert(
    measurements.comparison &&
      typeof measurements.comparison.node === "string" &&
      typeof measurements.comparison.runtime === "string" &&
      typeof measurements.comparison.architecture === "string" &&
      typeof measurements.comparison.kubernetes_version === "string" &&
      typeof measurements.comparison.kubelet_version === "string" &&
      measurements.profile_id ===
        digest(JSON.stringify(measurements.comparison)),
    "Invalid runtime profile",
  );
  assert(
    measurements.platform === "kind"
      ? measurements.comparison.provider?.startsWith("kind://docker/")
      : /^azure:\/\/\/subscriptions\/.+\/virtualMachineScaleSets\/.+\/virtualMachines\/[0-9]+$/i.test(
          measurements.comparison.provider || "",
        ),
    "Provider does not match platform",
  );
  assert(
    Array.isArray(measurements.samples) && measurements.samples.length === 10,
    "Exactly five pairs required",
  );
  assert(
    measurements.isolation_checks === true,
    "Missing negative isolation checks",
  );
  assert(
    measurements.seed?.id === "seed" &&
      measurements.seed.pair === 0 &&
      measurements.seed.scenario === "warm-peer",
    "Missing seed evidence",
  );
  const pairs = new Map(),
    paths = new Set(),
    ids = new Set(),
    timings = [];
  let runtimeFingerprint;
  for (const sample of [measurements.seed, ...measurements.samples]) {
    assert(
      sample && /^[a-z0-9-]+$/.test(sample.id || "") && !ids.has(sample.id),
      "Invalid or duplicate sample",
    );
    ids.add(sample.id);
    assert(
      Number.isInteger(sample.pair) &&
        sample.pair >= 0 &&
        sample.pair <= 5 &&
        ["upstream", "warm-peer"].includes(sample.scenario),
      "Invalid pair",
    );
    assert(
      sample.pair !== 0 || sample === measurements.seed,
      "Invalid seed pair",
    );
    assert(
      sample.image === measurements.image &&
        sample.runtime_cache_empty === true &&
        sample.profile_id === measurements.profile_id &&
        Number.isFinite(sample.pull_seconds) &&
        sample.pull_seconds > 0 &&
        safeNumber(sample.upstream_layer_bytes) &&
        safeNumber(sample.peer_layer_bytes),
      "Invalid sample",
    );
    const evidence = sample.evidence;
    assert(
      evidence &&
        /^[a-z0-9-]+\.json$/.test(evidence.path || "") &&
        /^[0-9a-f]{64}$/.test(evidence.sha256 || "") &&
        !paths.has(evidence.path),
      "Invalid evidence reference",
    );
    paths.add(evidence.path);
    const bytes = readEvidence(evidence.path);
    assert(digest(bytes) === evidence.sha256, "Raw evidence checksum mismatch");
    const raw = JSON.parse(bytes.toString());
    assert(
      raw.run === measurements.run &&
        raw.deployment_commit === measurements.deployment_commit &&
        raw.id === sample.id &&
        raw.scenario === sample.scenario &&
        raw.pull.image === sample.image &&
        raw.pull.runtime_cache_empty === true &&
        raw.pull.pull_seconds === sample.pull_seconds &&
        raw.pull.boundary === "cri-pull-complete" &&
        raw.pull.max_parallel_pulls === 1 &&
        typeof raw.pull.runtime_version === "string" &&
        raw.pull.runtime_version.includes(measurements.comparison.runtime) &&
        new RegExp(
          `^https://${sample.scenario === "upstream" ? "origin" : "peer"}-meter\\.[a-z0-9.-]+\\.svc/v2$`,
        ).test(raw.pull.endpoint || "") &&
        [raw.receiver_ip, raw.cache_ip, raw.peer_ip].every(
          (ip) => typeof ip === "string" && ip.length > 0,
        ) &&
        new Set([raw.receiver_ip, raw.cache_ip, raw.peer_ip]).size === 3,
      "Raw sample differs",
    );
    assert(
      /^[0-9a-f]{64}$/.test(raw.pull.containerd_binary_sha256 || "") &&
        raw.pull.crictl_binary_sha256 ===
          CRICTL[measurements.comparison.architecture]?.binary &&
        /v?1\.37\.0/.test(raw.pull.crictl_version || "") &&
        typeof raw.pull.containerd_config === "string" &&
        raw.pull.containerd_config.includes('root = "/work/root"') &&
        raw.pull.containerd_config.includes('state = "/work/state"') &&
        raw.pull.containerd_config.includes(
          'address = "/work/containerd.sock"',
        ) &&
        !/max_concurrent|concurrent_layer_fetch|transfer\.v1/.test(
          raw.pull.containerd_config,
        ) &&
        typeof raw.pull.registry_hosts === "string" &&
        raw.pull.registry_hosts.includes(`server = "${raw.pull.endpoint}"`),
      "Missing private runtime proof",
    );
    const fingerprint = JSON.stringify([
      raw.pull.runtime_version,
      raw.pull.containerd_binary_sha256,
      raw.pull.crictl_binary_sha256,
      raw.pull.containerd_config,
    ]);
    if (!runtimeFingerprint) runtimeFingerprint = fingerprint;
    assert(
      fingerprint === runtimeFingerprint,
      "Runtime changed between samples",
    );
    const origin = meterWindow.validate(
      raw.origin_events,
      raw.markers.origin,
      sample.scenario === "upstream" ? ["receiver"] : ["cache"],
    );
    const peer = meterWindow.validate(raw.peer_events, raw.markers.peer, [
      "receiver",
    ]);
    assert(
      origin.every(
        (r) =>
          r.client ===
          (sample.scenario === "upstream" ? raw.receiver_ip : raw.cache_ip),
      ) && peer.every((r) => r.client === raw.receiver_ip),
      "Ambiguous meter client",
    );
    cacheWindow.validate(raw.peer_ip, raw.cache_requests, peer);
    const measured = analyze(sample.image.split("@")[1], { origin, peer });
    assert(
      measured.upstream_layer_bytes === sample.upstream_layer_bytes &&
        measured.peer_layer_bytes === sample.peer_layer_bytes,
      "Layer attribution differs from raw evidence",
    );
    if (sample.pair === 0) {
      assert(sample.peer_layer_bytes > 0, "Seed has no peer-layer transfer");
      continue;
    }
    timings.push({
      id: sample.id,
      scenario: sample.scenario,
      pull_seconds: sample.pull_seconds,
      ...pullTiming(raw.pull, sample.scenario === "upstream" ? origin : peer),
    });
    const pair = pairs.get(sample.pair) || {};
    assert(!pair[sample.scenario], "Duplicate scenario");
    pair[sample.scenario] = sample;
    pairs.set(sample.pair, pair);
  }
  assert(pairs.size === 5, "Five distinct pairs required");
  let faster = 0,
    minReduction = 1;
  for (const pair of pairs.values()) {
    const base = pair.upstream,
      warm = pair["warm-peer"];
    assert(
      base &&
        warm &&
        base.upstream_layer_bytes > 0 &&
        base.peer_layer_bytes === 0 &&
        warm.peer_layer_bytes > 0 &&
        warm.upstream_layer_bytes * 10 <= base.upstream_layer_bytes,
      "Missing transfers or less than 90% upstream-byte reduction",
    );
    if (warm.pull_seconds < base.pull_seconds) faster++;
    minReduction = Math.min(
      minReduction,
      1 - warm.upstream_layer_bytes / base.upstream_layer_bytes,
    );
  }
  const upstream = stats(
    [...pairs.values()].map((p) => p.upstream.pull_seconds),
  );
  const warm = stats(
    [...pairs.values()].map((p) => p["warm-peer"].pull_seconds),
  );
  assert(
    warm.median < upstream.median && warm.p95 <= upstream.p95 && faster > 2,
    "Pull latency gate failed",
  );
  return {
    passed: true,
    platform: measurements.platform,
    pairs: 5,
    faster_pairs: faster,
    minimum_upstream_layer_byte_reduction: minReduction,
    statistics: { upstream, "warm-peer": warm },
    timing: timings,
    scope:
      measurements.platform === "kind"
        ? "Local fixture only; not AKS acceptance"
        : "AKS pull gate only",
  };
}

// Returns the commit Flux has fully applied, or null while a revision is pending or unhealthy.
function appliedCommit(kustomization) {
  const status = kustomization?.status;
  const revision = status?.lastAppliedRevision || "";
  const match = /@sha1:([0-9a-f]{40})$/.exec(revision);
  return match &&
    status.observedGeneration === kustomization.metadata?.generation &&
    status.lastAttemptedRevision === revision &&
    status.conditions?.some((c) => c.type === "Ready" && c.status === "True")
    ? match[1]
    : null;
}

function metrics(result, active, locked = active, expectedCommit) {
  const current =
    /^[0-9a-f]{40}$/.test(expectedCommit || "") &&
    result?.deployment_commit === expectedCommit;
  const passed =
    !locked &&
    current &&
    result?.status === "passed" &&
    result?.summary?.platform === "aks";
  const lines = [
    "# TYPE arc_cache_benchmark_in_progress gauge",
    `arc_cache_benchmark_in_progress ${active ? 1 : 0}`,
    "# TYPE arc_cache_benchmark_passed gauge",
    `arc_cache_benchmark_passed ${passed ? 1 : 0}`,
    "# TYPE arc_cache_benchmark_completed_timestamp_seconds gauge",
    `arc_cache_benchmark_completed_timestamp_seconds ${result?.completed_timestamp || 0}`,
    "# TYPE arc_cache_benchmark_pull_seconds gauge",
    "# TYPE arc_cache_benchmark_upstream_layer_bytes gauge",
    "# TYPE arc_cache_benchmark_peer_layer_bytes gauge",
  ];
  if (!locked && current && result?.status === "passed")
    for (const s of result.measurements.samples) {
      if (
        !["upstream", "warm-peer"].includes(s.scenario) ||
        !Number.isInteger(s.pair) ||
        s.pair < 1 ||
        s.pair > 5
      )
        continue;
      const labels = `{scenario="${s.scenario}",pair="${s.pair}"}`;
      lines.push(
        `arc_cache_benchmark_pull_seconds${labels} ${s.pull_seconds}`,
        `arc_cache_benchmark_upstream_layer_bytes${labels} ${s.upstream_layer_bytes}`,
        `arc_cache_benchmark_peer_layer_bytes${labels} ${s.peer_layer_bytes}`,
      );
    }
  return lines.join("\n") + "\n";
}

const namespace = process.env.BENCHMARK_NAMESPACE || "arc-benchmark";
const root = process.env.RESULT_DIR || "/results";
const apiRoot = `/api/v1/namespaces/${namespace}`;
const batchRoot = `/apis/batch/v1/namespaces/${namespace}`;
const lockName = "benchmark-run-lock";
// DEPLOYMENT_COMMIT pins installs without Flux; otherwise use the live Flux revision.
async function deployedCommit() {
  if (process.env.DEPLOYMENT_COMMIT) return process.env.DEPLOYMENT_COMMIT;
  const [ns, name] = (process.env.FLUX_KUSTOMIZATION || "").split("/");
  assert(ns && name, "Missing FLUX_KUSTOMIZATION");
  return appliedCommit(
    await api(
      "GET",
      `/apis/kustomize.toolkit.fluxcd.io/v1/namespaces/${ns}/kustomizations/${name}`,
    ),
  );
}
function api(method, endpoint, body) {
  const token = fs.readFileSync(
    "/var/run/secrets/kubernetes.io/serviceaccount/token",
    "utf8",
  );
  const ca = fs.readFileSync(
    "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt",
  );
  const payload = body === undefined ? undefined : JSON.stringify(body);
  return new Promise((resolve, reject) => {
    const request = https.request(
      {
        hostname: process.env.KUBERNETES_SERVICE_HOST,
        port: process.env.KUBERNETES_SERVICE_PORT_HTTPS || 443,
        path: endpoint,
        method,
        ca,
        agent: false,
        headers: {
          authorization: `Bearer ${token}`,
          ...(payload === undefined
            ? {}
            : {
                "content-type": "application/json",
                "content-length": Buffer.byteLength(payload),
              }),
        },
        timeout: 30000,
      },
      (response) => {
        const chunks = [];
        response.on("data", (chunk) => chunks.push(chunk));
        response.on("aborted", () =>
          reject(new Error("Kubernetes API response interrupted")),
        );
        response.on("error", reject);
        response.on("end", () => {
          const text = Buffer.concat(chunks).toString();
          if (response.statusCode < 200 || response.statusCode >= 300) {
            let reason = "";
            try {
              reason = JSON.parse(text).reason || "";
            } catch {
              /* not a Kubernetes Status */
            }
            const error = new Error(
              `Kubernetes API ${method} ${endpoint.split("?")[0]} returned ${response.statusCode}${reason ? ` (${reason})` : ""}`,
            );
            error.status = response.statusCode;
            return reject(error);
          }
          resolve(
            response.headers["content-type"]?.includes("json")
              ? JSON.parse(text)
              : text,
          );
        });
      },
    );
    request.on("timeout", () =>
      request.destroy(new Error("Kubernetes API timeout")),
    );
    request.on("error", reject);
    request.end(payload);
  });
}
async function optionalGet(endpoint) {
  try {
    return await api("GET", endpoint);
  } catch (error) {
    if (error.status === 404) return null;
    throw error;
  }
}
function atomic(name, value) {
  fs.mkdirSync(root, { recursive: true });
  const temp = path.join(root, `.${name}.${process.pid}`);
  fs.writeFileSync(temp, JSON.stringify(value) + "\n", { mode: 0o600 });
  fs.renameSync(temp, path.join(root, name));
}
function latest(read = fs.readFileSync) {
  try {
    return JSON.parse(read(path.join(root, "latest.json")));
  } catch (error) {
    if (error.code === "ENOENT") return null;
    throw error;
  }
}
function failedResult(previous, run, deploymentCommit, error) {
  const reason = String(error.message || "benchmark failed")
    .replace(/https?:\/\/\S+/g, "[redacted-url]")
    .replace(/[^\x20-\x7e]/g, " ")
    .slice(0, 240);
  return {
    ...(previous?.run === run &&
    previous?.deployment_commit === deploymentCommit
      ? previous
      : {}),
    status: "failed",
    run,
    deployment_commit: deploymentCommit,
    error: reason,
    completed_timestamp: Date.now() / 1000,
  };
}
function download(url, redirects = 0) {
  const parsed = new URL(url);
  assert(
    parsed.protocol === "https:" &&
      ["github.com", "release-assets.githubusercontent.com"].includes(
        parsed.hostname,
      ) &&
      redirects <= 3,
    "Unexpected crictl download location",
  );
  return new Promise((resolve, reject) => {
    const request = https.get(parsed, { timeout: 120000 }, (response) => {
      if ([301, 302, 303, 307, 308].includes(response.statusCode)) {
        response.resume();
        try {
          resolve(
            download(
              new URL(response.headers.location, parsed).toString(),
              redirects + 1,
            ),
          );
        } catch (error) {
          reject(error);
        }
        return;
      }
      if (response.statusCode !== 200) {
        response.resume();
        reject(new Error("crictl download failed"));
        return;
      }
      const chunks = [];
      let size = 0;
      response.on("data", (chunk) => {
        size += chunk.length;
        if (size > 64 * 1024 * 1024)
          request.destroy(new Error("crictl archive too large"));
        else chunks.push(chunk);
      });
      response.on("end", () => resolve(Buffer.concat(chunks)));
      response.on("aborted", () =>
        reject(new Error("crictl download interrupted")),
      );
      response.on("error", reject);
    });
    request.on("timeout", () =>
      request.destroy(new Error("crictl download timed out")),
    );
    request.on("error", () => reject(new Error("crictl download failed")));
  });
}
async function ensureCrictl(arch) {
  const expected = CRICTL[arch];
  assert(expected, "Unsupported crictl architecture");
  const filename = path.join(root, `crictl-${arch}`);
  if (fs.existsSync(filename)) {
    assert(
      digest(fs.readFileSync(filename)) === expected.binary,
      "Cached crictl checksum mismatch",
    );
    return;
  }
  const archive = await download(
    `https://github.com/kubernetes-sigs/cri-tools/releases/download/v1.37.0/crictl-v1.37.0-linux-${arch}.tar.gz`,
  );
  assert(
    digest(archive) === expected.archive,
    "crictl archive checksum mismatch",
  );
  const binary = cp.execFileSync("tar", ["-xzOf", "-", "crictl"], {
    input: archive,
    maxBuffer: 64 * 1024 * 1024,
  });
  assert(digest(binary) === expected.binary, "crictl binary checksum mismatch");
  const pending = `${filename}.${process.pid}.pending`;
  try {
    fs.writeFileSync(pending, binary, { mode: 0o755, flag: "wx" });
    fs.renameSync(pending, filename);
  } finally {
    if (fs.existsSync(pending)) fs.unlinkSync(pending);
  }
}
async function lockStatus() {
  const lock = await optionalGet(`${apiRoot}/configmaps/${lockName}`);
  if (!lock) return { locked: false, active: false };
  const job = await optionalGet(
    `${batchRoot}/jobs/${encodeURIComponent(lock.data.job)}`,
  );
  const terminal =
    job?.status?.conditions?.some(
      (c) => ["Complete", "Failed"].includes(c.type) && c.status === "True",
    ) ||
    (!job &&
      (latest()?.status === "failed" ||
        Date.now() - Date.parse(lock.metadata.creationTimestamp) > 6000000));
  return {
    locked: true,
    active: !terminal,
    job: lock.data.job,
    commit: lock.data.commit,
  };
}
function authorizeReview(review, expectedNamespace) {
  return (
    review?.status?.authenticated === true &&
    review.status.user?.username ===
      `system:serviceaccount:${expectedNamespace}:benchmark-trigger` &&
    review.status.audiences?.includes("arc-cache-benchmark") === true
  );
}
function jobFromTemplate(cron, run, commit) {
  assert(
    cron.spec.suspend === true,
    "Benchmark template must remain suspended",
  );
  assert(/^[0-9a-f]{40}$/.test(commit || ""), "Invalid deployment commit");
  const spec = structuredClone(cron.spec.jobTemplate.spec);
  const container = spec.template.spec.containers[0];
  container.env = container.env.filter(
    (env) => !["DEPLOYMENT_COMMIT", "BENCHMARK_RUN"].includes(env.name),
  );
  container.env.push(
    { name: "DEPLOYMENT_COMMIT", value: commit },
    { name: "BENCHMARK_RUN", value: run },
  );
  return {
    apiVersion: "batch/v1",
    kind: "Job",
    metadata: {
      name: run,
      labels: { "app.kubernetes.io/name": "arc-cache-benchmark" },
    },
    spec,
  };
}
async function trigger(token, expectedCommit) {
  assert(token && token.length < 32768, "Missing trigger token");
  assert(/^[0-9a-f]{40}$/.test(expectedCommit || ""), "Invalid commit");
  const review = await api(
    "POST",
    "/apis/authentication.k8s.io/v1/tokenreviews",
    {
      apiVersion: "authentication.k8s.io/v1",
      kind: "TokenReview",
      spec: { token, audiences: ["arc-cache-benchmark"] },
    },
  );
  assert(
    authorizeReview(
      review,
      process.env.TRIGGER_NAMESPACE || "arc-benchmark-runners",
    ),
    "Unauthorized trigger identity",
  );
  // Flux follows main; refuse (retryably) until it has applied the requested commit.
  if ((await deployedCommit()) !== expectedCommit)
    throw Object.assign(new Error("Requested commit is not deployed yet"), {
      status: 425,
    });
  const cron = await api("GET", `${batchRoot}/cronjobs/arc-cache-benchmark`);
  const run = `benchmark-${Date.now()}-${crypto.randomBytes(4).toString("hex")}`;
  const job = jobFromTemplate(cron, run, expectedCommit);
  await api("POST", `${apiRoot}/configmaps`, {
    apiVersion: "v1",
    kind: "ConfigMap",
    metadata: { name: lockName },
    data: { job: run, commit: expectedCommit },
  });
  try {
    // Clear the previous green result before submitting the Job. A stale lock is fail-closed.
    atomic("latest.json", {
      status: "running",
      run,
      deployment_commit: expectedCommit,
    });
    await api("POST", `${batchRoot}/jobs`, job);
  } catch (error) {
    atomic("latest.json", {
      status: "failed",
      run,
      deployment_commit: expectedCommit,
      completed_timestamp: Date.now() / 1000,
    });
    // Do not release an uncertain submission: the lock requires explicit operator recovery.
    throw error;
  }
  return run;
}
function serve() {
  const handler = async (req, res) => {
    try {
      const url = new URL(req.url, "http://benchmark");
      if (req.method === "POST" && url.pathname === "/trigger") {
        assert(req.socket.encrypted, "Trigger requires TLS");
        const match = /^Bearer ([A-Za-z0-9._-]+)$/.exec(
          req.headers.authorization || "",
        );
        const chunks = [];
        let length = 0;
        for await (const chunk of req) {
          length += chunk.length;
          assert(length <= 1024, "Trigger body too large");
          chunks.push(chunk);
        }
        const body = JSON.parse(Buffer.concat(chunks).toString());
        const run = await trigger(match?.[1], body.expected_commit);
        res.writeHead(202, { "content-type": "application/json" });
        res.end(JSON.stringify({ run }));
        return;
      }
      if (req.method === "GET" && url.pathname === "/metrics") {
        const lock = await lockStatus();
        res.writeHead(200, { "content-type": "text/plain; version=0.0.4" });
        const commit = await deployedCommit().catch(() => null);
        res.end(metrics(latest(), lock.active, lock.locked, commit));
        return;
      }
      if (
        req.method === "GET" &&
        /^\/results\/(?:latest\.json|benchmark-[0-9]+-[0-9a-f]{8}\/[a-z0-9-]+\.json)$/.test(
          url.pathname,
        )
      ) {
        if (url.pathname === "/results/latest.json") {
          const lock = await lockStatus();
          const result = latest();
          if (lock.locked && !lock.active) {
            res.writeHead(200, { "content-type": "application/json" });
            res.end(
              JSON.stringify({
                ...(result?.run === lock.job ? result : {}),
                status: "failed",
                run: lock.job,
                deployment_commit: lock.commit,
                error: "Job ended without releasing lock",
              }),
            );
            return;
          }
          if (lock.locked && result?.status !== "running") {
            res.writeHead(200, { "content-type": "application/json" });
            res.end(
              JSON.stringify({
                status: "running",
                run: lock.job,
                deployment_commit: lock.commit,
              }),
            );
            return;
          }
        }
        const file = path.join(root, url.pathname.slice("/results/".length));
        const contents = fs.readFileSync(file);
        res.writeHead(200, {
          "content-type": "application/json",
          "x-content-type-options": "nosniff",
        });
        res.end(contents);
        return;
      }
      res.writeHead(404);
      res.end();
    } catch (error) {
      const reasons = { 409: "benchmark locked", 425: "commit not deployed" };
      const status = reasons[error.status]
        ? error.status
        : error.code === "ENOENT"
          ? 404
          : 503;
      res.writeHead(status, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: reasons[status] || "request failed" }));
      console.error(`Benchmark server request failed: ${error.message}`);
    }
  };
  http.createServer(handler).listen(8080, "0.0.0.0");
  const credentials = () => ({
    key: fs.readFileSync("/server-tls/tls.key"),
    cert: fs.readFileSync("/server-tls/tls.crt"),
  });
  const secure = https
    .createServer(credentials(), handler)
    .listen(8443, "0.0.0.0");
  setInterval(() => {
    try {
      secure.setSecureContext(credentials());
    } catch {
      console.error("Cannot reload server certificate");
    }
  }, 60000).unref();
}

function parseLines(text) {
  return text
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
}
function podIdentity(pod) {
  assert(
    pod?.metadata?.uid &&
      pod.status?.podIP &&
      pod.status.phase === "Running" &&
      pod.status.containerStatuses?.length === 1 &&
      pod.status.containerStatuses[0].ready &&
      pod.status.containerStatuses[0].restartCount === 0,
    "Expected one healthy, unrestarted service pod",
  );
  return JSON.stringify([
    pod.metadata.uid,
    pod.status.podIP,
    pod.status.containerStatuses[0].containerID,
  ]);
}
async function onePod(label) {
  const pods = await api(
    "GET",
    `${apiRoot}/pods?labelSelector=${encodeURIComponent(label)}`,
  );
  assert(pods.items.length === 1, "Expected exactly one service pod");
  podIdentity(pods.items[0]);
  return pods.items[0];
}
async function podLog(pod, container) {
  return api(
    "GET",
    `${apiRoot}/pods/${encodeURIComponent(pod)}/log?container=${encodeURIComponent(container)}`,
  );
}
async function snapshot(pods, identities) {
  const result = {};
  for (const [key, pod] of Object.entries(pods)) {
    const current = await api("GET", `${apiRoot}/pods/${pod.metadata.name}`);
    assert(
      podIdentity(current) === identities[key],
      `${key} restarted or changed`,
    );
    result[key] = await podLog(
      pod.metadata.name,
      key === "cache" ? "nginx" : "meter",
    );
  }
  return result;
}
function delta(before, after) {
  assert(after.startsWith(before), "Log rotated or changed during measurement");
  return parseLines(after.slice(before.length));
}
function receiver(run, id, node, image, endpoint, runtime, arch) {
  const spec = JSON.parse(fs.readFileSync("/app/receiver-pod.json"));
  spec.metadata.name = `${run}-${id}`;
  spec.metadata.namespace = namespace;
  spec.metadata.labels["benchmark.github-runner-demo/run"] = run;
  spec.spec.nodeName = node;
  const selector = (
    process.env.BENCHMARK_NODE_SELECTOR ||
    "workload=github-runners,cache.github-runner-demo/ready=true"
  )
    .split(",")
    .map((item) => item.split("="));
  assert(
    selector.every(
      (item) =>
        item.length === 2 &&
        item.every((value) => /^[A-Za-z0-9._/-]+$/.test(value)),
    ),
    "Invalid receiver node selector",
  );
  spec.spec.nodeSelector = Object.fromEntries(selector);
  spec.spec.containers[0].command = ["node", "/app/benchmark.js", "receive"];
  spec.spec.containers[0].env = [
    { name: "BENCHMARK_IMAGE", value: image },
    { name: "BENCHMARK_ENDPOINT", value: endpoint },
    { name: "BENCHMARK_RUNTIME", value: runtime },
    { name: "BENCHMARK_ARCH", value: arch },
    { name: "BENCHMARK_NAMESPACE", value: namespace },
  ];
  spec.spec.containers[0].volumeMounts.push(
    { name: "code", mountPath: "/app", readOnly: true },
    { name: "tools", mountPath: "/benchmark-tools", readOnly: true },
  );
  const containerd =
    process.env.BENCHMARK_CONTAINERD_PATH || "/usr/bin/containerd";
  assert(
    /^\/(?:[a-zA-Z0-9._-]+\/)*containerd$/.test(containerd),
    "Invalid containerd path",
  );
  spec.spec.volumes.find((volume) => volume.name === "binary").hostPath.path =
    containerd;
  spec.spec.volumes.push(
    { name: "code", configMap: { name: "arc-cache-benchmark-code" } },
    {
      name: "tools",
      persistentVolumeClaim: {
        claimName: "arc-cache-benchmark-results",
        readOnly: true,
      },
    },
  );
  spec.spec.activeDeadlineSeconds = 2100;
  return spec;
}
function receive() {
  const pull = cp.execFileSync(
    process.execPath,
    [
      "/app/sample.js",
      process.env.BENCHMARK_IMAGE,
      process.env.BENCHMARK_ENDPOINT,
      "/benchmark-ca/ca.crt",
      process.env.BENCHMARK_RUNTIME,
      process.env.BENCHMARK_ARCH,
    ],
    { encoding: "utf8", timeout: 1900000 },
  );
  const markers = cp.execFileSync(
    process.execPath,
    [
      "/app/barrier.js",
      `https://peer-meter.${namespace}.svc`,
      `https://origin-meter.${namespace}.svc`,
      "/benchmark-ca/ca.crt",
      "/benchmark-client/tls.crt",
      "/benchmark-client/tls.key",
    ],
    { encoding: "utf8", timeout: 260000 },
  );
  console.log(
    JSON.stringify({ pull: JSON.parse(pull), markers: JSON.parse(markers) }),
  );
}
async function verifyTag(origin, credentials, expected = IMAGE.split("@")[1]) {
  const get = (endpoint, headers, limit) =>
    new Promise((resolve, reject) => {
      const request = https.get(
        new URL(endpoint, origin),
        { ...credentials, headers, timeout: 60000, agent: false },
        (response) => {
          if (response.statusCode !== 200) {
            response.resume();
            return reject(
              new Error("Super-Linter tag preflight request failed"),
            );
          }
          const chunks = [];
          let size = 0;
          response.on("data", (chunk) => {
            size += chunk.length;
            if (size > limit)
              response.destroy(
                new Error("Super-Linter tag preflight response too large"),
              );
            else chunks.push(chunk);
          });
          response.on("aborted", () =>
            reject(
              new Error("Super-Linter tag preflight response interrupted"),
            ),
          );
          response.on("error", () =>
            reject(new Error("Super-Linter tag preflight response failed")),
          );
          response.on("end", () => resolve(Buffer.concat(chunks)));
        },
      );
      request.on("timeout", () =>
        request.destroy(new Error("Super-Linter tag preflight timed out")),
      );
      request.on("error", () =>
        reject(new Error("Super-Linter tag preflight connection failed")),
      );
    });
  const params = new URLSearchParams({
    service: "ghcr.io",
    scope: "repository:super-linter/super-linter:pull",
  });
  const tokenBody = await get(
    `/token?${params}`,
    { accept: "application/json" },
    65536,
  );
  let token;
  try {
    token = JSON.parse(tokenBody).token;
  } catch {
    fail("Invalid Super-Linter token response");
  }
  assert(
    typeof token === "string" &&
      token.length > 0 &&
      token.length <= 16384 &&
      /^[\x21-\x7e]+$/.test(token),
    "Invalid Super-Linter token response",
  );
  const manifest = await get(
    "/v2/super-linter/super-linter/manifests/v9.0.0",
    {
      authorization: `Bearer ${token}`,
      accept: "application/vnd.oci.image.index.v1+json",
    },
    8 * 1024 * 1024,
  );
  const actual = `sha256:${digest(manifest)}`;
  assert(
    actual === expected,
    "Super-Linter v9 tag digest differs from pinned image",
  );
  return actual;
}
async function probe() {
  const ca = fs.readFileSync("/benchmark-ca/ca.crt");
  const cert = fs.readFileSync("/benchmark-client/tls.crt");
  const key = fs.readFileSync("/benchmark-client/tls.key");
  const denied = (url, credentials) =>
    new Promise((resolve) => {
      const request = https.get(
        `${url}/v2/`,
        { ca, ...credentials, timeout: 10000, agent: false },
        (response) => {
          response.resume();
          resolve(response.statusCode >= 400);
        },
      );
      request.on("timeout", () => request.destroy());
      request.on("error", () => resolve(true));
    });
  assert(
    (await denied(`https://origin-meter.${namespace}.svc`, {})) &&
      (await denied(`https://peer-meter.${namespace}.svc`, {})) &&
      (await denied(`https://registry-cache.${namespace}.svc`, { cert, key })),
    "mTLS isolation probe failed",
  );
  const fixture = process.env.BENCHMARK_KIND_FIXTURE === "true";
  const tagDigest = fixture
    ? null
    : await verifyTag(`https://origin-meter.${namespace}.svc`, {
        ca,
        cert,
        key,
      });
  console.log(
    JSON.stringify({
      isolation_checks: true,
      tag_digest: tagDigest,
      tag_verification: fixture ? "skipped-kind-fixture" : "verified",
    }),
  );
}
async function waitPod(name) {
  for (let i = 0; i < 2200; i++) {
    const pod = await optionalGet(`${apiRoot}/pods/${name}`);
    if (pod) {
      if (pod.status?.containerStatuses?.some((s) => s.restartCount !== 0))
        fail("Receiver restarted");
      if (pod.status?.phase === "Failed") {
        // Only the fixed, secret-free sample stage marker is surfaced from receiver logs.
        const log = await podLog(name, "receiver").catch(() => "");
        const stage = /^Private CRI sample failed at ([a-z-]+)\.$/m.exec(
          String(log),
        )?.[1];
        fail(stage ? `Receiver failed at ${stage}` : "Receiver failed");
      }
      if (pod.status?.phase === "Succeeded") {
        assert(
          pod.status.podIP &&
            pod.status.containerStatuses?.length === 1 &&
            pod.status.containerStatuses[0].state?.terminated?.exitCode === 0,
          "Incomplete receiver",
        );
        return pod;
      }
    }
    await sleep(1000);
  }
  fail("Receiver timed out");
}
async function removePod(name) {
  await api("DELETE", `${apiRoot}/pods/${name}`, {
    apiVersion: "v1",
    kind: "DeleteOptions",
    propagationPolicy: "Foreground",
  });
  for (let i = 0; i < 120; i++) {
    if (!(await optionalGet(`${apiRoot}/pods/${name}`))) return;
    await sleep(1000);
  }
  fail("Receiver deletion timed out");
}
async function collect() {
  const run = process.env.BENCHMARK_RUN;
  const deploymentCommit = process.env.DEPLOYMENT_COMMIT;
  assert(/^benchmark-[0-9]+-[0-9a-f]{8}$/.test(run || ""), "Invalid run");
  assert(
    /^[0-9a-f]{40}$/.test(deploymentCommit || ""),
    "Invalid deployment commit",
  );
  const lock = await api("GET", `${apiRoot}/configmaps/${lockName}`);
  assert(
    lock.data.job === run && lock.data.commit === deploymentCommit,
    "Benchmark lock belongs to another job",
  );
  const owner = await api("GET", `${batchRoot}/jobs/${run}`);
  assert(owner.metadata.uid, "Missing benchmark Job identity");
  const fixture = process.env.BENCHMARK_KIND_FIXTURE === "true";
  const image = process.env.BENCHMARK_IMAGE || IMAGE;
  assert(fixture || image === IMAGE, "AKS requires pinned Super-Linter v9");
  assert(
    /^ghcr\.io\/[^@\s]+@sha256:[0-9a-f]{64}$/.test(image),
    "Invalid image",
  );
  const selector =
    process.env.BENCHMARK_NODE_SELECTOR ||
    "workload=github-runners,cache.github-runner-demo/ready=true";
  const nodes = await api(
    "GET",
    `/api/v1/nodes?labelSelector=${encodeURIComponent(selector)}`,
  );
  const node = nodes.items.find(
    (n) =>
      n.metadata.labels?.["kubernetes.io/os"] === "linux" &&
      n.status.conditions?.some(
        (c) => c.type === "Ready" && c.status === "True",
      ),
  );
  assert(node, "No ready benchmark receiver node");
  const provider = node.spec.providerID || "";
  assert(
    fixture
      ? provider.startsWith("kind://docker/")
      : /^azure:\/\/\/subscriptions\/.+\/virtualMachineScaleSets\/.+\/virtualMachines\/[0-9]+$/i.test(
          provider,
        ),
    "Node provider does not match declared platform",
  );
  const runtime = node.status.nodeInfo.containerRuntimeVersion?.replace(
    /^containerd:\/\//,
    "",
  );
  const arch = node.metadata.labels["kubernetes.io/arch"];
  assert(
    /^\d+\.\d+\.\d+/.test(runtime || "") && ["amd64", "arm64"].includes(arch),
    "Unsupported receiver runtime",
  );
  const serverVersion = await api("GET", "/version");
  assert(
    /^v\d+\.\d+\.\d+/.test(serverVersion.gitVersion || ""),
    "Missing Kubernetes version",
  );
  await ensureCrictl(arch);
  const comparison = {
    node: node.metadata.name,
    node_uid: node.metadata.uid,
    instance_type:
      node.metadata.labels["node.kubernetes.io/instance-type"] || "",
    architecture: arch,
    runtime,
    provider,
    kubernetes_version: serverVersion.gitVersion,
    kubelet_version: node.status.nodeInfo.kubeletVersion,
  };
  const profile = digest(JSON.stringify(comparison));
  const measurements = {
    schema_version: 1,
    run,
    deployment_commit: deploymentCommit,
    platform: fixture ? "kind" : "aks",
    image,
    comparison,
    profile_id: profile,
    seed: null,
    samples: [],
  };
  const progress = () =>
    atomic("latest.json", {
      status: "running",
      run,
      deployment_commit: deploymentCommit,
      measurements,
    });
  progress();
  const pods = {
    origin: await onePod("app=origin-meter"),
    peer: await onePod("app=peer-meter"),
    cache: await onePod("app=registry-cache"),
  };
  assert(
    fixture || pods.cache.spec.nodeName !== node.metadata.name,
    "Cache and receiver must use different nodes",
  );
  const identities = Object.fromEntries(
    Object.entries(pods).map(([k, p]) => [k, podIdentity(p)]),
  );
  for (const [key, pod] of Object.entries(pods)) {
    assert(
      !pod.spec.hostNetwork &&
        pod.spec.containers.length === 1 &&
        pod.spec.containers[0].name === (key === "cache" ? "nginx" : "meter") &&
        /@sha256:[0-9a-f]{64}$/.test(pod.spec.containers[0].image) &&
        !pod.spec.initContainers?.length,
      "Unexpected service pod configuration",
    );
    if (key !== "cache") {
      const container = pod.spec.containers[0];
      assert(
        !container.envFrom?.length &&
          container.image === process.env.BENCHMARK_METER_IMAGE,
        "Unexpected meter image or environment source",
      );
      const entries = container.env || [];
      const env = Object.fromEntries(entries.map((e) => [e.name, e.value]));
      assert(
        Object.keys(env).length === entries.length &&
          entries.every((e) => typeof e.value === "string") &&
          env.METER_TLS_CERT === "/tls/server/tls.crt" &&
          env.METER_TLS_KEY === "/tls/server/tls.key" &&
          !env.NODE_OPTIONS &&
          !env.NODE_PATH &&
          !env.NODE_EXTRA_CA_CERTS &&
          !env.SSL_CERT_FILE &&
          !env.HTTP_PROXY &&
          !env.HTTPS_PROXY &&
          !env.ALL_PROXY,
        "Unexpected meter TLS or execution environment",
      );
      if (key === "origin") {
        assert(
          env.METER_UPSTREAM === "https://ghcr.io" &&
            env.METER_TOKEN_ENABLED === "true" &&
            env.METER_TOKEN_REALM ===
              `https://origin-meter.${namespace}.svc/token` &&
            env.METER_CLIENT_IDENTITIES ===
              "cache=/clients/cache/tls.crt,receiver=/clients/receiver/tls.crt" &&
            env.METER_CLIENT_CA_FILES ===
              "/client-ca/cache/ca.crt,/client-ca/receiver/ca.crt" &&
            !env.METER_UPSTREAM_CA &&
            !env.METER_UPSTREAM_CLIENT_CERT &&
            !env.METER_UPSTREAM_CLIENT_KEY &&
            (!env.METER_REDIRECT_HOSTS ||
              env.METER_REDIRECT_HOSTS ===
                "pkg-containers.githubusercontent.com"),
          "Unexpected origin meter trust or route",
        );
      } else {
        assert(
          env.METER_UPSTREAM === `https://registry-cache.${namespace}.svc` &&
            env.METER_CLIENT_IDENTITIES ===
              "receiver=/clients/receiver/tls.crt" &&
            env.METER_CLIENT_CA_FILES === "/client-ca/receiver/ca.crt" &&
            env.METER_UPSTREAM_CA === "/upstream-ca/ca.crt" &&
            env.METER_UPSTREAM_CLIENT_CERT === "/upstream-client/tls.crt" &&
            env.METER_UPSTREAM_CLIENT_KEY === "/upstream-client/tls.key" &&
            (!env.METER_TOKEN_ENABLED || env.METER_TOKEN_ENABLED === "false"),
          "Unexpected peer meter trust or route",
        );
      }
    }
    const endpoints = await api(
      "GET",
      `${apiRoot}/endpoints/${key === "cache" ? "registry-cache" : `${key}-meter`}`,
    );
    const addresses = (endpoints.subsets || []).flatMap(
      (s) => s.addresses || [],
    );
    assert(
      addresses.length === 1 &&
        addresses[0].ip === pod.status.podIP &&
        !(endpoints.subsets || []).some((s) => s.notReadyAddresses?.length),
      "Unexpected service endpoints",
    );
  }
  const config = await api(
    "GET",
    `${apiRoot}/configmaps/registry-cache-config`,
  );
  const meterConfig = await api(
    "GET",
    `${apiRoot}/configmaps/registry-meter-code`,
  );
  assert(
    meterConfig.data["meter.js"] === fs.readFileSync("/app/meter.js", "utf8"),
    "Deployed meter differs",
  );
  assert(
    /^[0-9a-f]{64}$/.test(process.env.BENCHMARK_CACHE_AUTH_SHA256 || "") &&
      digest(config.data["auth.js"] || "") ===
        process.env.BENCHMARK_CACHE_AUTH_SHA256,
    "Deployed cache authentication differs",
  );
  const nginx = config.data["nginx.conf"] || "";
  assert(
    nginx.includes("ssl_verify_client on;") &&
      nginx.includes("proxy_ssl_verify on;") &&
      nginx.includes(`server origin-meter.${namespace}.svc:443;`) &&
      nginx.includes(`proxy_ssl_name origin-meter.${namespace}.svc;`),
    "Cache authentication or origin routing differs",
  );
  const routes = [...nginx.matchAll(/^\s*proxy_pass\s+(\S+);/gm)]
    .map((match) => match[1])
    .sort();
  assert(
    JSON.stringify([...new Set(routes)]) ===
      JSON.stringify(
        [
          "http://127.0.0.1:8081$uri",
          "https://origin_meter$uri",
          "https://origin_meter/token$is_args$args",
        ].sort(),
      ),
    "Cache has an unmetered route",
  );
  const configHash = digest(JSON.stringify([config.data, meterConfig.data]));
  const runDir = path.join(root, run);
  fs.mkdirSync(runDir, { mode: 0o700 });
  const verifier = receiver(
    run,
    "probe",
    node.metadata.name,
    image,
    `https://peer-meter.${namespace}.svc/v2`,
    runtime,
    arch,
  );
  verifier.metadata.ownerReferences = [
    {
      apiVersion: "batch/v1",
      kind: "Job",
      name: run,
      uid: owner.metadata.uid,
      controller: true,
      blockOwnerDeletion: false,
    },
  ];
  verifier.spec.containers[0].command = ["node", "/app/benchmark.js", "probe"];
  verifier.spec.containers[0].env.push({
    name: "BENCHMARK_KIND_FIXTURE",
    value: fixture ? "true" : "false",
  });
  verifier.spec.containers[0].securityContext = {
    runAsNonRoot: true,
    runAsUser: 1000,
    allowPrivilegeEscalation: false,
    readOnlyRootFilesystem: true,
    capabilities: { drop: ["ALL"] },
  };
  verifier.spec.containers[0].volumeMounts =
    verifier.spec.containers[0].volumeMounts.filter((mount) =>
      ["code", "client", "ca"].includes(mount.name),
    );
  verifier.spec.volumes = verifier.spec.volumes.filter((volume) =>
    ["code", "client", "ca"].includes(volume.name),
  );
  await api("POST", `${apiRoot}/pods`, verifier);
  try {
    await waitPod(verifier.metadata.name);
    const checks = JSON.parse(await podLog(verifier.metadata.name, "receiver"));
    assert(checks.isolation_checks === true, "Missing mTLS isolation proof");
    assert(
      fixture
        ? checks.tag_verification === "skipped-kind-fixture" &&
            checks.tag_digest === null
        : checks.tag_verification === "verified" &&
            checks.tag_digest === image.split("@")[1],
      "Missing or mismatched Super-Linter v9 tag verification",
    );
    measurements.isolation_checks = true;
    measurements.tag_digest = checks.tag_digest;
    measurements.tag_verification = checks.tag_verification;
    progress();
  } finally {
    await removePod(verifier.metadata.name);
  }
  for (const [id, scenario, pair] of [
    ["seed", "warm-peer", 0],
    ...Array.from({ length: 5 }, (_, i) => [
      [`pair${i + 1}-base`, "upstream", i + 1],
      [`pair${i + 1}-warm`, "warm-peer", i + 1],
    ]).flat(),
  ]) {
    const before = await snapshot(pods, identities);
    const endpoint = `https://${scenario === "upstream" ? "origin" : "peer"}-meter.${namespace}.svc/v2`;
    const pod = receiver(
      run,
      id,
      node.metadata.name,
      image,
      endpoint,
      runtime,
      arch,
    );
    pod.metadata.ownerReferences = [
      {
        apiVersion: "batch/v1",
        kind: "Job",
        name: run,
        uid: owner.metadata.uid,
        controller: true,
        blockOwnerDeletion: false,
      },
    ];
    await api("POST", `${apiRoot}/pods`, pod);
    try {
      const completed = await waitPod(pod.metadata.name);
      const output = JSON.parse(await podLog(pod.metadata.name, "receiver"));
      let after;
      for (let attempt = 0; attempt < 40; attempt++) {
        after = await snapshot(pods, identities);
        if (
          after.origin.includes(output.markers.origin) &&
          after.peer.includes(output.markers.peer)
        )
          break;
        if (attempt === 39) fail("Relay barrier was not logged");
        await sleep(250);
      }
      const configAfter = await api(
        "GET",
        `${apiRoot}/configmaps/registry-cache-config`,
      );
      const meterAfter = await api(
        "GET",
        `${apiRoot}/configmaps/registry-meter-code`,
      );
      assert(
        digest(JSON.stringify([configAfter.data, meterAfter.data])) ===
          configHash,
        "Meter or cache configuration changed",
      );
      const currentNode = await api(
        "GET",
        `/api/v1/nodes/${encodeURIComponent(node.metadata.name)}`,
      );
      assert(
        currentNode.metadata.uid === comparison.node_uid &&
          currentNode.status.nodeInfo.containerRuntimeVersion ===
            node.status.nodeInfo.containerRuntimeVersion &&
          currentNode.status.nodeInfo.kubeletVersion ===
            comparison.kubelet_version &&
          currentNode.spec.providerID === comparison.provider &&
          (await api("GET", "/version")).gitVersion ===
            comparison.kubernetes_version,
        "Receiver node changed",
      );
      const originEvents = delta(before.origin, after.origin);
      const peerEvents = delta(before.peer, after.peer);
      const cacheRequests = delta(before.cache, after.cache).map((r) => ({
        peer: r.peer,
        method: r.method,
        uri: typeof r.uri === "string" ? r.uri.split("?")[0] : r.uri,
        status: r.status,
        bytes: r.bytes,
        cache: r.cache,
      }));
      const raw = {
        run,
        deployment_commit: deploymentCommit,
        id,
        scenario,
        pull: output.pull,
        markers: output.markers,
        origin_events: originEvents,
        peer_events: peerEvents,
        cache_requests: cacheRequests,
        receiver_ip: completed.status.podIP,
        cache_ip: pods.cache.status.podIP,
        peer_ip: pods.peer.status.podIP,
      };
      const origin = meterWindow.validate(
        originEvents,
        output.markers.origin,
        scenario === "upstream" ? ["receiver"] : ["cache"],
      );
      const peer = meterWindow.validate(peerEvents, output.markers.peer, [
        "receiver",
      ]);
      assert(
        origin.every(
          (r) =>
            r.client ===
            (scenario === "upstream" ? raw.receiver_ip : raw.cache_ip),
        ) && peer.every((r) => r.client === raw.receiver_ip),
        "Ambiguous meter clients",
      );
      cacheWindow.validate(raw.peer_ip, cacheRequests, peer);
      const measured = analyze(image.split("@")[1], { origin, peer });
      assert(
        output.pull.image === image &&
          output.pull.endpoint === endpoint &&
          output.pull.runtime_cache_empty === true &&
          output.pull.boundary === "cri-pull-complete",
        "Invalid private-runtime measurement",
      );
      assert(
        scenario === "upstream"
          ? measured.upstream_layer_bytes > 0 && measured.peer_layer_bytes === 0
          : measured.peer_layer_bytes > 0,
        "No metered layer transfer",
      );
      const bytes = Buffer.from(JSON.stringify(raw) + "\n");
      fs.writeFileSync(path.join(runDir, `${id}.json`), bytes, { mode: 0o600 });
      const sample = {
        id,
        pair,
        scenario,
        image,
        profile_id: profile,
        runtime_cache_empty: true,
        pull_seconds: output.pull.pull_seconds,
        upstream_layer_bytes: measured.upstream_layer_bytes,
        peer_layer_bytes: measured.peer_layer_bytes,
        evidence: { path: `${id}.json`, sha256: digest(bytes) },
      };
      if (pair) measurements.samples.push(sample);
      else measurements.seed = sample;
      progress();
    } finally {
      await removePod(pod.metadata.name);
    }
  }
  const summary = evaluate(
    measurements,
    (filename) => fs.readFileSync(path.join(runDir, filename)),
    fixture,
  );
  atomic("latest.json", {
    status: "passed",
    run,
    deployment_commit: deploymentCommit,
    completed_timestamp: Date.now() / 1000,
    measurements,
    summary,
  });
}
async function release(run) {
  const lock = await api("GET", `${apiRoot}/configmaps/${lockName}`);
  assert(lock.data.job === run, "Cannot release another run lock");
  await api("DELETE", `${apiRoot}/configmaps/${lockName}`, {
    apiVersion: "v1",
    kind: "DeleteOptions",
    preconditions: {
      uid: lock.metadata.uid,
      resourceVersion: lock.metadata.resourceVersion,
    },
  });
}
function requestResult(method, endpoint, options = {}) {
  const secure = options.secure === true;
  const library = secure ? https : http;
  return new Promise((resolve, reject) => {
    const request = library.request(
      {
        hostname: `arc-cache-benchmark.${namespace}.svc`,
        port: secure ? 8443 : 8080,
        path: endpoint,
        method,
        timeout: 30000,
        ...(secure
          ? {
              ca: fs.readFileSync(
                process.env.BENCHMARK_CA_FILE || "/var/run/benchmark-ca/ca.crt",
              ),
            }
          : {}),
        headers: {
          ...(options.token
            ? { authorization: `Bearer ${options.token}` }
            : {}),
          ...(options.body ? { "content-type": "application/json" } : {}),
        },
      },
      (response) => {
        const chunks = [];
        let size = 0;
        response.on("data", (chunk) => {
          size += chunk.length;
          if (size > 20 * 1024 * 1024)
            request.destroy(new Error("Result too large"));
          else chunks.push(chunk);
        });
        response.on("aborted", () =>
          reject(new Error("Benchmark response interrupted")),
        );
        response.on("error", reject);
        response.on("end", () => {
          if (response.statusCode < 200 || response.statusCode >= 300)
            return reject(
              Object.assign(
                new Error(`Benchmark service returned ${response.statusCode}`),
                { status: response.statusCode },
              ),
            );
          resolve(Buffer.concat(chunks));
        });
      },
    );
    request.on("timeout", () =>
      request.destroy(new Error("Benchmark request timed out")),
    );
    request.on("error", reject);
    request.end(options.body ? JSON.stringify(options.body) : undefined);
  });
}
async function client(directory, allowKind = false) {
  assert(directory, "Specify a new output directory");
  fs.mkdirSync(directory, { mode: 0o700 });
  const expectedCommit = process.env.GITHUB_SHA;
  assert(
    /^[0-9a-f]{40}$/.test(expectedCommit || ""),
    "GITHUB_SHA must be the deployment commit",
  );
  const token = fs
    .readFileSync(
      process.env.BENCHMARK_TOKEN_FILE || "/var/run/benchmark/token",
      "utf8",
    )
    .trim();
  let started;
  // A push to main deploys asynchronously; wait for Flux instead of failing early.
  const deployDeadline = Date.now() + 2100000;
  for (;;) {
    try {
      started = JSON.parse(
        await requestResult("POST", "/trigger", {
          secure: true,
          token,
          body: { expected_commit: expectedCommit },
        }),
      );
      break;
    } catch (error) {
      if (error.status !== 425 || Date.now() > deployDeadline) {
        if (error.status === 425)
          error.message = `Flux has not deployed ${expectedCommit}`;
        throw error;
      }
      console.error(`Waiting for Flux to deploy ${expectedCommit}`);
      await sleep(15000);
    }
  }
  assert(
    /^benchmark-[0-9]+-[0-9a-f]{8}$/.test(started.run || ""),
    "Invalid run response",
  );
  let result;
  const deadline = Date.now() + 6000000;
  while (Date.now() < deadline) {
    try {
      result = JSON.parse(
        await requestResult("GET", "/results/latest.json", { secure: true }),
      );
      if (
        result.run === started.run &&
        result.deployment_commit === expectedCommit &&
        ["passed", "failed"].includes(result.status)
      )
        break;
    } catch (error) {
      console.error(`Waiting for result: ${error.message}`);
    }
    await sleep(10000);
  }
  assert(
    result?.run === started.run &&
      result.deployment_commit === expectedCommit &&
      ["passed", "failed"].includes(result.status),
    "Benchmark result timed out",
  );
  fs.writeFileSync(
    path.join(directory, "latest.json"),
    JSON.stringify(result) + "\n",
    { mode: 0o600 },
  );
  const rawDir = path.join(directory, "raw");
  fs.mkdirSync(rawDir, { mode: 0o700 });
  const measurements = result.measurements;
  if (measurements)
    assert(
      measurements.run === started.run &&
        measurements.deployment_commit === expectedCommit,
      "Result identity differs from requested benchmark",
    );
  for (const sample of [
    measurements?.seed,
    ...(measurements?.samples || []),
  ].filter(Boolean)) {
    const name = sample.evidence.path;
    assert(/^[a-z0-9-]+\.json$/.test(name), "Invalid result filename");
    const bytes = await requestResult(
      "GET",
      `/results/${started.run}/${name}`,
      { secure: true },
    );
    assert(
      digest(bytes) === sample.evidence.sha256,
      "Downloaded raw evidence checksum mismatch",
    );
    fs.writeFileSync(path.join(rawDir, name), bytes, { mode: 0o600 });
  }
  assert(
    result.status === "passed",
    `In-cluster benchmark failed: ${result.error || "no diagnostic available"}`,
  );
  const summary = evaluate(
    measurements,
    (name) => fs.readFileSync(path.join(rawDir, name)),
    allowKind,
  );
  assert(summary.passed, "Downloaded evidence failed verification");
  console.log(JSON.stringify({ run: started.run, summary }));
}
async function main() {
  if (process.argv[2] === "serve") return serve();
  if (process.argv[2] === "receive") return receive();
  if (process.argv[2] === "probe") return probe();
  if (process.argv[2] === "trigger")
    return client(process.argv[3], process.argv[4] === "--kind-fixture");
  if (process.argv[2] === "run") {
    try {
      await collect();
    } catch (error) {
      const failed = failedResult(
        latest(),
        process.env.BENCHMARK_RUN,
        process.env.DEPLOYMENT_COMMIT,
        error,
      );
      console.error(`Benchmark failed: ${failed.error}`);
      atomic("latest.json", failed);
      process.exitCode = 1;
    }
    await release(process.env.BENCHMARK_RUN);
    return;
  }
  if (process.argv[2] === "evaluate") {
    const file = process.argv[3],
      directory = process.argv[4],
      allowKind = process.argv[5] === "--kind-fixture";
    const input = JSON.parse(fs.readFileSync(file));
    if (input.measurements)
      assert(input.status === "passed", "Result did not pass");
    const value = input.measurements || input;
    const dir = fs.realpathSync(directory);
    console.log(
      JSON.stringify(
        evaluate(
          value,
          (filename) => {
            const filePath = path.join(dir, filename);
            assert(
              !fs.lstatSync(filePath).isSymbolicLink() &&
                fs.realpathSync(filePath).startsWith(`${dir}${path.sep}`),
              "Evidence must be a regular file in the raw directory",
            );
            return fs.readFileSync(filePath);
          },
          allowKind,
        ),
      ),
    );
    return;
  }
  fail(
    "Usage: benchmark.js trigger OUTPUT_DIRECTORY [--kind-fixture] | evaluate MEASUREMENTS RAW_DIRECTORY [--kind-fixture]",
  );
}
if (require.main === module)
  main().catch((error) => {
    console.error(`FAIL: ${error.message}`);
    process.exitCode = 1;
  });
module.exports = {
  evaluate,
  pullTiming,
  metrics,
  appliedCommit,
  stats,
  digest,
  authorizeReview,
  jobFromTemplate,
  latest,
  failedResult,
  api,
  verifyTag,
  probe,
};
