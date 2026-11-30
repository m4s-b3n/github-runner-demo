# Performance evidence and acceptance

## What executes where?

Flux installs benchmark resources and private Prometheus/Grafana. The manual
**Run demo** workflow runs a real unchanged Docker action on ARC, then triggers
controlled benchmark work inside AKS. Prometheus observes that work; it does
not execute pulls or establish whether a receiving runtime was empty.

The privileged measurement path is trusted platform code, not a permission
given to ordinary ARC workload Pods. Receiving runtimes use isolated roots,
state and sockets. **Never purge or mount the live host runtime's store/socket.**
The host containerd binary may be mounted read-only to match the tested version.

## Mandatory gate

Use the same pinned Super-Linter digest, receiving node, hardware/runtime
profile and concurrency for at least **five upstream/warm pairs**.
Every receiving runtime starts empty; the remote cache stays warm.
The live Super-Linter `v9.0.0` tag must still resolve to the pinned benchmark
digest; an upstream retag requires a reviewed update, not a silent substitution.

All of these must pass:

1. Every warm pull transfers **at least 90% fewer upstream layer bytes**.
2. Warm median CRI pull-completion time improves.
3. Warm nearest-rank p95 does not regress.
4. A majority of paired pulls are faster.

Missing evidence, restarts/counter resets, ambiguous or incomplete transfers,
different images/profiles and node-local image hits fail. A passing Docker
action, cache HIT count or dashboard screenshot cannot pass this gate.

## Exact evidence versus monitoring

TLS origin/cache-front relays count actual successful blob response-body bytes,
including verified GHCR/CDN redirects. Authentication and manifest traffic are
excluded. The upstream baseline uses the same instrumented relay, so includes
forwarding overhead; it is not an unmediated GHCR benchmark.

Raw per-sample records retain runtime-empty proof, timings, image/layer
attribution and upstream/peer bytes. Results must match the requested benchmark
run and the commit Flux reported applied; an old successful run cannot satisfy a new request.
Never publish private keys, authorization headers, signed CDN query strings or
unfiltered private image paths.

Prometheus keeps bounded sample/scenario labels and latest benchmark state.
Grafana compares durations, savings and pass/fail. This lean profile scrapes
the benchmark exporter only; node/cAdvisor collectors and default dashboards
are disabled. It does not provide CPU/disk diagnostics.
During a run, after failure, or before any run, the dashboard must not
present an older green result as current success.
Exact per-run records are retained as GitHub Actions artifacts; monitoring is
for diagnosis and trends, not the acceptance authority.

Workflow step timing excludes runner startup and earlier image pulls.
GitHub queue duration includes scheduling: it is **not** runner-ready
latency. Do not invent missing timings or report them as zero.

## Private Grafana access

The normal four-stage workflow needs no local Kubernetes access. Optional
dashboard access requires an authorized operator kubeconfig, the configured
operator API CIDR, and Kubernetes permission to port-forward/read the Grafana
admin Secret. Azure subscription ownership alone is not Kubernetes data access;
bootstrap does not grant the operator cluster administration for this purpose.
See [optional kubectl access](quickstart.md#optional-inspect-aks-with-kubectl)
for connecting and the limits of the read-only role.

```sh
kubectl -n monitoring port-forward --address 127.0.0.1 \
  service/kube-prometheus-stack-grafana 3000:80
```

Open `http://127.0.0.1:3000` and the **ARC cache benchmark** dashboard.
The user is `admin`; the generated password is the `admin-password` key of
Secret `monitoring/kube-prometheus-stack-grafana`. Retrieve it only in a private
operator session, never workflow logs or chat. Neither service is public.

## Verification scope

See [Contributing](../CONTRIBUTING.md) for fast offline checks. Native Terraform
tests make no cloud calls. Unit-test evidence is synthetic; kind fixtures are
developer checks, never AKS acceptance.

Real cache tests cover representative transfers, concurrency, persistence,
leaf-certificate rotation and native eviction independently of the paired gate.
Cache [retention/restart boundaries](decisions.md) still apply.
An isolated kind run exercised all five pairs against a small public image,
including raw-file hashes and failed-run evidence retention. Kind results
remain explicitly ineligible for the AKS pass metric. Rootless Buildx and
server-side ARC admission checks also passed locally.

Azure bootstrap/state migration, live GitHub App/PAT authentication, AKS Cilium/storage,
actual ARC execution and the final five-pair result require the configured
operator deployment. They have not been verified by offline tests.
Present customer acceleration only after **Deploy and every Demo job pass**.
