"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const {
  evaluate,
  pullTiming,
  metrics,
  appliedCommit,
  digest,
  stats,
  authorizeReview,
  jobFromTemplate,
  latest,
  failedResult,
  api,
  verifyTag,
  probe,
} = require("../platform/benchmark/benchmark");
const { analyze } = require("../platform/benchmark/analyze");
const { validate: window } = require("../platform/benchmark/meter-window");
const fs = require("node:fs");
const path = require("node:path");
const { execFileSync } = require("node:child_process");
const https = require("node:https");
const { EventEmitter } = require("node:events");

const image =
  "ghcr.io/super-linter/super-linter@sha256:7620fb6f07a1908b0642d9ddc4f49da7d9f2b9497bcafee4d3d151d1e5567c0b";
const run = "benchmark-123456-12345678",
  commit = "a".repeat(40);
const root = image.split("@")[1],
  layer = `sha256:${"1".repeat(64)}`,
  config = `sha256:${"2".repeat(64)}`;
const originMarker = "a".repeat(32),
  peerMarker = "b".repeat(32);
const comparison = {
  node: "runner",
  node_uid: "uid",
  instance_type: "test",
  architecture: "amd64",
  runtime: "2.0.0",
  provider: "kind://docker/node",
  kubernetes_version: "v1.37.0",
  kubelet_version: "v1.37.0",
};

test("Kubernetes DELETE bodies have exact JSON framing", async (t) => {
  const originalRead = fs.readFileSync;
  t.mock.method(fs, "readFileSync", (file, ...args) =>
    String(file).startsWith("/var/run/secrets/kubernetes.io/serviceaccount/")
      ? "credential"
      : originalRead(file, ...args),
  );
  let observed;
  t.mock.method(https, "request", (options, callback) => {
    const request = new EventEmitter();
    request.end = (payload) => {
      observed = { options, payload };
      const response = new EventEmitter();
      response.statusCode = 200;
      response.headers = { "content-type": "application/json" };
      callback(response);
      process.nextTick(() => {
        response.emit("data", Buffer.from("{}"));
        response.emit("end");
      });
    };
    return request;
  });
  const body = {
    apiVersion: "v1",
    kind: "DeleteOptions",
    propagationPolicy: "Foreground",
    note: "é",
  };
  await api("DELETE", "/api/v1/namespaces/example/pods/fixture", body);
  assert.equal(observed.options.headers["content-type"], "application/json");
  assert.equal(
    observed.options.headers["content-length"],
    Buffer.byteLength(observed.payload),
  );
  assert.deepEqual(JSON.parse(observed.payload), body);
});

test("tag preflight authenticates via the meter and hashes the actual index bytes", async (t) => {
  const manifest = Buffer.from('{"schemaVersion":2,"manifests":[]}\n');
  const expected = `sha256:${digest(manifest)}`;
  let responses = [],
    requests = [];
  t.mock.method(https, "get", (url, options, callback) => {
    requests.push({ url: String(url), options });
    const request = new EventEmitter(),
      next = responses.shift();
    process.nextTick(() => {
      const response = new EventEmitter();
      response.statusCode = next.status;
      response.resume = () => {};
      response.destroy = (error) => response.emit("error", error);
      callback(response);
      if (next.status === 200) {
        response.emit("data", next.body);
        response.emit("end");
      }
    });
    return request;
  });
  const run = (body) => {
    responses = [
      { status: 200, body: Buffer.from('{"token":"private-token"}') },
      { status: 200, body },
    ];
    requests = [];
    return verifyTag(
      "https://origin-meter.example.svc",
      { ca: "ca", cert: "cert", key: "key" },
      expected,
    );
  };
  assert.equal(await run(manifest), expected);
  const tokenUrl = new URL(requests[0].url);
  assert.equal(tokenUrl.pathname, "/token");
  assert.equal(
    tokenUrl.searchParams.get("scope"),
    "repository:super-linter/super-linter:pull",
  );
  assert.equal(tokenUrl.searchParams.get("service"), "ghcr.io");
  assert.equal(
    requests[1].url,
    "https://origin-meter.example.svc/v2/super-linter/super-linter/manifests/v9.0.0",
  );
  assert.equal(
    requests[1].options.headers.authorization,
    "Bearer private-token",
  );
  assert.equal(
    requests[1].options.headers.accept,
    "application/vnd.oci.image.index.v1+json",
  );
  assert.equal(requests[1].options.cert, "cert");
  await assert.rejects(
    run(Buffer.concat([manifest, Buffer.from(" ")])),
    /tag digest differs/,
  );
  responses = [{ status: 200, body: Buffer.from('{"token":"bad\\nsecret"}') }];
  await assert.rejects(
    verifyTag("https://origin-meter.example.svc", {}, expected),
    /Invalid Super-Linter token/,
  );
  responses = [{ status: 403 }];
  await assert.rejects(
    verifyTag("https://origin-meter.example.svc", {}, expected),
    /preflight request failed/,
  );
});

test("kind isolation probe explicitly skips the production tag preflight", async (t) => {
  const previous = process.env.BENCHMARK_KIND_FIXTURE;
  process.env.BENCHMARK_KIND_FIXTURE = "true";
  t.after(() =>
    previous === undefined
      ? delete process.env.BENCHMARK_KIND_FIXTURE
      : (process.env.BENCHMARK_KIND_FIXTURE = previous),
  );
  t.mock.method(fs, "readFileSync", () => Buffer.from("credential"));
  const urls = [];
  t.mock.method(https, "get", (url, options, callback) => {
    urls.push(url);
    const request = new EventEmitter();
    process.nextTick(() => callback({ statusCode: 403, resume() {} }));
    return request;
  });
  let output;
  t.mock.method(console, "log", (value) => {
    output = JSON.parse(value);
  });
  await probe();
  assert.equal(urls.length, 3);
  assert.deepEqual(output, {
    isolation_checks: true,
    tag_digest: null,
    tag_verification: "skipped-kind-fixture",
  });
});

function event(path, bytes, extra = {}) {
  return {
    method: "GET",
    path,
    blob: path.includes("/blobs/"),
    status: 200,
    body_bytes: bytes,
    complete: true,
    ...extra,
  };
}
const manifest = event(`/v2/test/manifests/${root}`, 10, {
  manifest_valid: true,
  oci: {
    kind: "manifest",
    digest: root,
    media_type: "application/vnd.oci.image.manifest.v1+json",
    config,
    layers: [layer],
  },
});
const blob = event(`/v2/test/blobs/${layer}`, 100);
function events(records, identity, client, marker) {
  const result = [];
  for (const [index, record] of records.entries()) {
    const shared = {
      id: String(index),
      client,
      client_identity: identity,
      client_cert_sha256: "c".repeat(64),
      started: "time",
      method: record.method,
      path: record.path,
      blob: record.blob,
    };
    result.push({ ...shared, event: "start" }, { ...shared, ...record });
  }
  result.push({ event: "barrier", marker, active: 0 });
  return result;
}
function fixture() {
  const files = new Map(),
    samples = [];
  for (let pair = 1; pair <= 5; pair++)
    for (const scenario of ["upstream", "warm-peer"]) {
      const base = scenario === "upstream";
      const id = `pair${pair}-${base ? "base" : "warm"}`;
      const seconds = base ? 10 + pair : 5 + pair;
      const peer = base ? [] : [manifest, blob];
      const raw = {
        run,
        deployment_commit: commit,
        id,
        scenario,
        pull: {
          image,
          runtime_cache_empty: true,
          pull_seconds: seconds,
          boundary: "cri-pull-complete",
          max_parallel_pulls: 1,
          runtime_version: "containerd 2.0.0",
          containerd_binary_sha256: "d".repeat(64),
          crictl_binary_sha256:
            "8329d8bca6d1ca8357ec2ee45495002e2b5676945bafb1480853ab763dbc26b4",
          crictl_version: "crictl version v1.37.0",
          containerd_config:
            'root = "/work/root"\nstate = "/work/state"\naddress = "/work/containerd.sock"',
          registry_hosts: `server = "https://${base ? "origin" : "peer"}-meter.arc-benchmark.svc/v2"`,
          endpoint: `https://${base ? "origin" : "peer"}-meter.arc-benchmark.svc/v2`,
        },
        origin_events: events(
          base ? [manifest, blob] : [],
          base ? "receiver" : "cache",
          base ? "receiver-ip" : "cache-ip",
          originMarker,
        ),
        peer_events: events(peer, "receiver", "receiver-ip", peerMarker),
        markers: { origin: originMarker, peer: peerMarker },
        receiver_ip: "receiver-ip",
        cache_ip: "cache-ip",
        peer_ip: "peer-ip",
        cache_requests: peer.map((r) => ({
          peer: "peer-ip",
          method: r.method,
          uri: r.path,
          status: r.status,
          bytes: r.body_bytes,
          cache: "HIT",
        })),
      };
      const bytes = Buffer.from(JSON.stringify(raw));
      files.set(`${id}.json`, bytes);
      samples.push({
        id,
        pair,
        scenario,
        image,
        profile_id: digest(JSON.stringify(comparison)),
        runtime_cache_empty: true,
        pull_seconds: seconds,
        upstream_layer_bytes: base ? 100 : 0,
        peer_layer_bytes: base ? 0 : 100,
        evidence: { path: `${id}.json`, sha256: digest(bytes) },
      });
    }
  const seed = structuredClone(samples[1]);
  const seedRaw = JSON.parse(files.get(seed.evidence.path));
  seed.id = seedRaw.id = "seed";
  seed.pair = 0;
  seed.evidence.path = "seed.json";
  const seedBytes = Buffer.from(JSON.stringify(seedRaw));
  seed.evidence.sha256 = digest(seedBytes);
  files.set(seed.evidence.path, seedBytes);
  return {
    measurements: {
      run,
      deployment_commit: commit,
      platform: "kind",
      image,
      comparison,
      isolation_checks: true,
      tag_digest: null,
      tag_verification: "skipped-kind-fixture",
      profile_id: digest(JSON.stringify(comparison)),
      seed,
      samples,
    },
    files,
  };
}
const evaluateFixture = ({ measurements, files }, kind = true) =>
  evaluate(measurements, (name) => files.get(name), kind);

test("complete paired evidence passes only with explicit fixture mode", () => {
  const f = fixture();
  assert.throws(() => evaluateFixture(f, false), /AKS evidence/);
  const summary = evaluateFixture(f);
  assert.equal(summary.passed, true);
  assert.match(summary.scope, /not AKS acceptance/);
  assert.equal(summary.faster_pairs, 5);
});
test("AKS acceptance requires the verified live v9 tag digest", () => {
  const f = fixture();
  f.measurements.platform = "aks";
  f.measurements.comparison = {
    ...f.measurements.comparison,
    provider:
      "azure:///subscriptions/test/virtualMachineScaleSets/runners/virtualMachines/1",
  };
  f.measurements.profile_id = digest(JSON.stringify(f.measurements.comparison));
  for (const sample of [f.measurements.seed, ...f.measurements.samples])
    sample.profile_id = f.measurements.profile_id;
  assert.throws(() => evaluateFixture(f, false), /tag verification/);
  f.measurements.tag_verification = "verified";
  f.measurements.tag_digest = `sha256:${"0".repeat(64)}`;
  assert.throws(() => evaluateFixture(f, false), /tag verification/);
  f.measurements.tag_digest = root;
  assert.equal(evaluateFixture(f, false).platform, "aks");
});
test("exact raw bytes and derived counters are checked", () => {
  const f = fixture(),
    sample = f.measurements.samples[0];
  f.files.set(
    sample.evidence.path,
    Buffer.concat([f.files.get(sample.evidence.path), Buffer.from(" ")]),
  );
  assert.throws(() => evaluateFixture(f), /checksum/);
  sample.evidence.sha256 = digest(f.files.get(sample.evidence.path));
  sample.upstream_layer_bytes++;
  assert.throws(() => evaluateFixture(f), /attribution/);
});
test("receiver runtime must keep node-default pull concurrency", () => {
  const f = fixture(),
    sample = f.measurements.samples[0];
  const raw = JSON.parse(f.files.get(sample.evidence.path));
  raw.pull.containerd_config += "\nmax_concurrent_downloads = 1";
  const bytes = Buffer.from(JSON.stringify(raw));
  f.files.set(sample.evidence.path, bytes);
  sample.evidence.sha256 = digest(bytes);
  assert.throws(() => evaluateFixture(f), /private runtime proof/);
});
test("pull timing splits layer transfer from the post-transfer tail", () => {
  const blob = (started, completed, extra = {}) => ({
    method: "GET",
    blob: true,
    status: 200,
    started,
    completed,
    ...extra,
  });
  assert.deepEqual(
    pullTiming({ ended: "2026-01-01T00:01:30.000Z" }, [
      blob("2026-01-01T00:00:05.000Z", "2026-01-01T00:00:20.000Z"),
      blob("2026-01-01T00:00:02.000Z", "2026-01-01T00:00:10.000Z"),
      blob("2026-01-01T00:00:00.000Z", "2026-01-01T00:05:00.000Z", {
        blob: false,
      }),
    ]),
    { layer_transfer_seconds: 18, after_last_byte_seconds: 70 },
  );
  assert.equal(pullTiming({}, [blob("time", "time")]), null);
  assert.equal(pullTiming({ ended: "2026-01-01T00:00:00Z" }, []), null);
});
test("rejects missing samples, local hits, and noncomparable profiles", () => {
  const f = fixture();
  f.measurements.samples.pop();
  assert.throws(() => evaluateFixture(f), /five pairs/);
  const g = fixture();
  g.measurements.samples[1].runtime_cache_empty = false;
  assert.throws(() => evaluateFixture(g), /Invalid sample/);
  const h = fixture();
  h.measurements.samples[1].profile_id = "wrong";
  assert.throws(() => evaluateFixture(h), /Invalid sample/);
  const missingSeed = fixture();
  delete missingSeed.measurements.seed;
  assert.throws(() => evaluateFixture(missingSeed), /seed evidence/);
  const missingProbe = fixture();
  delete missingProbe.measurements.isolation_checks;
  assert.throws(() => evaluateFixture(missingProbe), /isolation checks/);
  const wrongRun = fixture();
  wrongRun.measurements.run = "benchmark-123456-ffffffff";
  assert.throws(() => evaluateFixture(wrongRun), /Raw sample differs/);
});
test("upstream reduction is checked at the exact 90 percent boundary", () => {
  function withOriginBytes(bytes) {
    const f = fixture(),
      sample = f.measurements.samples[1];
    const raw = JSON.parse(f.files.get(sample.evidence.path));
    raw.origin_events = events(
      [event(blob.path, bytes)],
      "cache",
      "cache-ip",
      originMarker,
    );
    const encoded = Buffer.from(JSON.stringify(raw));
    f.files.set(sample.evidence.path, encoded);
    sample.evidence.sha256 = digest(encoded);
    sample.upstream_layer_bytes = bytes;
    return f;
  }
  assert.equal(evaluateFixture(withOriginBytes(10)).passed, true);
  assert.throws(() => evaluateFixture(withOriginBytes(11)), /90%/);
});
test("rejects foreign and incomplete meter windows and unknown layer evidence", () => {
  const base = events(
    [manifest, blob],
    "receiver",
    "receiver-ip",
    originMarker,
  );
  assert.throws(
    () => window(base.slice(1), originMarker, ["receiver"]),
    /incomplete/i,
  );
  assert.throws(() => window(base, originMarker, ["cache"]), /Unexpected/);
  assert.throws(
    () =>
      analyze(root, {
        origin: [manifest, event(`/v2/test/blobs/sha256:${"f".repeat(64)}`, 1)],
        peer: [],
      }),
    /absent/,
  );
});
test("p95 uses nearest rank and fails a tail regression", () => {
  assert.deepEqual(stats([10, 4, 8, 6, 2]), { median: 6, p95: 10 });
  const f = fixture(),
    sample = f.measurements.samples[9];
  const raw = JSON.parse(f.files.get(sample.evidence.path));
  raw.pull.pull_seconds = 20;
  const bytes = Buffer.from(JSON.stringify(raw));
  f.files.set(sample.evidence.path, bytes);
  sample.evidence.sha256 = digest(bytes);
  sample.pull_seconds = 20;
  assert.throws(() => evaluateFixture(f), /latency gate/);
});
test("only a healthy, fully applied Flux revision counts as deployed", () => {
  const revision = `main@sha1:${commit}`;
  const ready = () => ({
    metadata: { generation: 2 },
    status: {
      observedGeneration: 2,
      lastAppliedRevision: revision,
      lastAttemptedRevision: revision,
      conditions: [{ type: "Ready", status: "True" }],
    },
  });
  assert.equal(appliedCommit(ready()), commit);
  const pending = ready();
  pending.status.lastAttemptedRevision = `main@sha1:${"b".repeat(40)}`;
  assert.equal(appliedCommit(pending), null);
  const unhealthy = ready();
  unhealthy.status.conditions[0].status = "False";
  assert.equal(appliedCommit(unhealthy), null);
  const stale = ready();
  stale.metadata.generation = 3;
  assert.equal(appliedCommit(stale), null);
  assert.equal(appliedCommit(undefined), null);
});
test("metrics never publish stale green or run-specific labels", () => {
  const f = fixture();
  const result = {
    status: "passed",
    summary: { platform: "aks" },
    measurements: f.measurements,
    deployment_commit: commit,
    completed_timestamp: 123,
  };
  assert.match(
    metrics(result, false, false, commit),
    /arc_cache_benchmark_passed 1/,
  );
  assert.match(
    metrics(result, true, true, commit),
    /arc_cache_benchmark_passed 0/,
  );
  assert.doesNotMatch(
    metrics(result, true, true, commit),
    /arc_cache_benchmark_pull_seconds\{/,
  );
  assert.match(
    metrics(result, false, true, commit),
    /arc_cache_benchmark_passed 0/,
  );
  assert.match(
    metrics(result, false, false, "b".repeat(40)),
    /arc_cache_benchmark_passed 0/,
  );
  assert.doesNotMatch(metrics(result, false, false, commit), /run_id/);
  result.summary.platform = "kind";
  assert.match(
    metrics(result, false, false, commit),
    /arc_cache_benchmark_passed 0/,
  );
});
test("Helm injects benchmark code byte-for-byte", () => {
  const chart = path.resolve(__dirname, "../platform/benchmark");
  const output = execFileSync(
    "helm",
    [
      "template",
      "benchmark-runner",
      chart,
      "-n",
      "arc-benchmark",
      "-s",
      "templates/config.yaml",
    ],
    { encoding: "utf8" },
  );
  const lines = output.split("\n");
  for (const name of [
    "benchmark.js",
    "analyze.js",
    "meter-window.js",
    "cache-window.js",
    "sample.js",
    "barrier.js",
    "receiver-pod.json",
    "meter.js",
  ]) {
    const start = lines.indexOf(`  ${name}: |`);
    assert.notEqual(start, -1, name);
    const body = [];
    for (
      let i = start + 1;
      i < lines.length && lines[i].startsWith("    ");
      i++
    )
      body.push(lines[i].slice(4));
    while (body.at(-1) === "") body.pop();
    assert.equal(
      body.join("\n") + "\n",
      fs.readFileSync(path.join(chart, name), "utf8"),
      name,
    );
  }
  const cron = execFileSync(
    "helm",
    [
      "template",
      "benchmark-runner",
      chart,
      "-n",
      "arc-benchmark",
      "-s",
      "templates/cronjob.yaml",
    ],
    { encoding: "utf8" },
  );
  const auth = fs.readFileSync(
    path.resolve(chart, "../registry-cache/files/auth.js"),
  );
  assert.ok(
    cron.includes(digest(auth)),
    "CronJob must pin the current cache auth code",
  );
});
test("only the projected trigger identity and fixed installed template are accepted", () => {
  const review = {
    status: {
      authenticated: true,
      user: {
        username:
          "system:serviceaccount:arc-benchmark-runners:benchmark-trigger",
      },
      audiences: ["arc-cache-benchmark"],
    },
  };
  assert.equal(authorizeReview(review, "arc-benchmark-runners"), true);
  assert.equal(authorizeReview(review, "arc-benchmark"), false);
  assert.equal(
    authorizeReview(
      { ...review, status: { ...review.status, audiences: ["other"] } },
      "arc-benchmark-runners",
    ),
    false,
  );
  const cron = {
    spec: {
      suspend: true,
      jobTemplate: {
        spec: {
          backoffLimit: 0,
          template: {
            spec: {
              serviceAccountName: "benchmark-controller",
              containers: [
                {
                  command: ["node", "/app/benchmark.js", "run"],
                  env: [{ name: "BENCHMARK_NAMESPACE", value: "x" }],
                },
              ],
            },
          },
        },
      },
    },
  };
  const job = jobFromTemplate(cron, run, commit);
  assert.equal(
    job.spec.template.spec.serviceAccountName,
    "benchmark-controller",
  );
  assert.deepEqual(job.spec.template.spec.containers[0].command, [
    "node",
    "/app/benchmark.js",
    "run",
  ]);
  assert.deepEqual(job.spec.template.spec.containers[0].env.slice(1), [
    { name: "DEPLOYMENT_COMMIT", value: commit },
    { name: "BENCHMARK_RUN", value: run },
  ]);
  assert.equal(
    cron.spec.jobTemplate.spec.template.spec.containers[0].env.length,
    1,
  );
  assert.throws(() => jobFromTemplate(cron, run, "main"), /Invalid/);
  cron.spec.suspend = false;
  assert.throws(() => jobFromTemplate(cron, run, commit), /suspended/);
});
test("corrupt result storage fails closed and failed runs retain only their own sanitized evidence", () => {
  const missing = Object.assign(new Error("missing"), { code: "ENOENT" });
  const denied = Object.assign(new Error("denied"), { code: "EACCES" });
  assert.equal(
    latest(() => {
      throw missing;
    }),
    null,
  );
  assert.throws(
    () =>
      latest(() => {
        throw denied;
      }),
    /denied/,
  );
  assert.throws(() => latest(() => "{broken"), SyntaxError);
  const previous = {
    run,
    deployment_commit: commit,
    status: "running",
    measurements: fixture().measurements,
  };
  const failed = failedResult(
    previous,
    run,
    commit,
    new Error("pull failed https://example.com/private?sig=secret"),
  );
  assert.equal(failed.measurements.samples.length, 10);
  assert.equal(failed.status, "failed");
  assert.doesNotMatch(failed.error, /secret/);
  assert.equal(
    failedResult(
      previous,
      "benchmark-123456-ffffffff",
      commit,
      new Error("failed"),
    ).measurements,
    undefined,
  );
});
