# In-cluster benchmark

Install this chart in `arc-benchmark` after a separate `registry-cache` release
in that namespace with `benchmark.enabled=true`. The cache release supplies
the meters, receiver client certificate, and `cache-server-ca` issuer. The
chart creates a suspended CronJob template; it never schedules benchmarks.
The `cacheAuthSha256` value pins the deployed cache authentication script;
update it when intentionally changing `platform/registry-cache/files/auth.js`.
The result PVC needs ReadWriteMany storage (default `azurefile-csi`).

Run an ARC job **in `arc-benchmark-runners`**, using the `benchmark-trigger` service
account, pod label `benchmark.github-runner-demo/trigger: "true"`, and these
read-only volumes:

- projected service-account token, audience `arc-cache-benchmark`, at
  `/var/run/benchmark/token`;
- the public CA bundle at `/var/run/benchmark-ca/ca.crt`, copied into the runner
  namespace without the CA private key.

The trigger account has no Kubernetes RBAC. The results service reads the
applied revision of the Flux Kustomization in `fluxKustomization` and rejects
triggers (HTTP 425, retried by the client for 35 minutes) until it equals the
requested commit. Installs without Flux, such as kind, set `deploymentCommit`
instead. From a checked-out repository in the pinned Actions runner image, with
`GITHUB_SHA` set to that commit, run:

```sh
/home/runner/externals/node24/bin/node platform/benchmark/benchmark.js trigger benchmark-results
```

The client uses TLS and an audience-bound TokenReview, triggers exactly the
installed template, waits for completion, downloads `latest.json` and the raw
JSON files, and rechecks every raw checksum and byte attribution. Failed runs
also download all completed raw samples and include a sanitized reason. Upload
that directory even on failure. The Job deadline is 90 minutes and the client
timeout is 100 minutes; allow at least 120 minutes for the workflow. Re-evaluate
a successful result without a cluster:

```sh
node platform/benchmark/benchmark.js evaluate benchmark-results/latest.json benchmark-results/raw
```

Fixture runs require an explicit `--kind-fixture` for the trigger or offline
evaluation and never produce an AKS pass metric. The Job creates short-lived receiver Pods
on one selected runner node. Each uses a fresh private containerd store in an
`emptyDir`; the host containerd binary and libraries are read-only, and no host
runtime socket or storage is touched. The receiver root filesystem is read-only;
containerd state, its NRI socket and temporary mounts stay under `/work`.
Configure `nodeSelector` and `containerdPath`
to match the node image. The controller downloads the official cri-tools
v1.37.0 release once per architecture, verifies the pinned archive and binary
SHA-256 hashes, and caches the executable on the results PVC; all receivers
mount it read-only. No host crictl or package installation is required. The
controller image contains Node, tar and trusted TLS roots. The CRI v1 tool
supports Kubernetes v1.27 and newer; upstream recommends matching minor versions.
Receivers require privileged execution in this isolated namespace. A run uses
one seed plus five upstream/warm pairs, no retries. Receivers pull one image at a
time but keep the host containerd's default layer download and unpack concurrency,
like node job pulls; evaluation rejects concurrency overrides. The summary's
`timing` entries split each pair pull into metered layer transfer and the
remainder after the last body byte (mostly decompression/unpack). The remainder
compares clocks across nodes. Both are informational, not gate inputs.
Before AKS measurements, the mTLS probe resolves Super-Linter `v9.0.0` through
the origin meter and requires the actual index body to hash to the pinned
image digest. Kind fixtures explicitly skip this check and cannot pass AKS acceptance.

The results service offers `/metrics` and `/results/latest.json` on port 8080,
and the authenticated trigger and results on TLS port 8443. Raw evidence is
at `/results/<run>/<sample>.json`. Metrics use only bounded scenario and pair
labels. A Kubernetes ConfigMap lock prevents concurrent runs. If a Job is
terminated before cleanup, the lock remains and the pass metric is zero; an
operator must first confirm that the Job and its receivers have stopped before
deleting `benchmark-run-lock`. Never automatically reset a stale lock.

`benchmark-controller` can create/delete Pods only in this namespace, read
meter logs, endpoints, configuration and the lock, get its Job, and get/list
Nodes plus read `/version` to verify one comparable receiver.
`benchmark-results` can read the suspended template, create/read Jobs and
create/read the lock in this namespace, and create TokenReviews. Only the
result server's fixed trigger handler constructs Jobs from the template.
