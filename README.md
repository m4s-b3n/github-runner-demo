# ARC on AKS: transparent image-cache demo

GitHub runners using the official **volume-backed Kubernetes mode**: no DinD,
rewritten Docker actions or replacement upstream image names.

## Architecture

```mermaid
flowchart TB
  Operator["Operator: bootstrap once"] --> Foundation["Azure state, identities, Key Vault<br/>GitHub environments"]
  Foundation -. "scoped OIDC configuration" .-> Deploy["Hosted Actions: Terraform deploy / teardown"]
  Git["Repository main branch"] --> Flux
  Deploy --> AKS

  subgraph AKS["AKS: one cluster per deployed environment"]
    Flux["Flux + Helm"] -. "reconciles platform" .-> ARC["Official ARC controllers"]
    Flux -.-> Cache["Private TLS GHCR cache<br/>PVC + native size / inactivity eviction"]
    Flux -.-> Builder["Rootless BuildKit"]
    Flux -.-> Benchmark["Isolated benchmark Jobs<br/>fresh runtimes + separate cache"]
    ARC --> Jobs["Runner / Docker-action Pods"]
    Jobs --> Runtime["Node containerd"]
    Jobs --> Builder
    Runtime --> Cache
    Builder --> Cache
    Benchmark --> Gate["Required pull-performance gate"]
    Benchmark --> Metrics["Prometheus / Grafana"]
  end

  Actions["GitHub: Run demo"] --> ARC
  Foundation -. "private vault credential delivery" .-> ARC
  Cache -- "cache misses" --> GHCR["Public ghcr.io"]
  Runtime -- "direct pulls" --> Other["Docker Hub, Quay, MCR, ..."]
  Builder -- "direct pulls" --> Other
```

Terraform owns Azure; Flux owns Kubernetes. Workload runners have **no Azure
deployment permission**. The performance gate compares controlled upstream/warm
pulls; dashboard graphs and successful linting alone cannot pass it.

## Quickstart

Run these commands in **Bash from the repository root**. First complete the
[prerequisites](docs/prerequisites.md): operator tools/permissions and either an
ARC PAT or GitHub App for this public repository. Push the reviewed code to `main`
before dispatching workflows.

The demo runs in **Azure AKS**, orchestrated by **GitHub Actions**. Local kind
clusters are only for developer testing, never a demo deployment prerequisite.

### 1. Bootstrap once

Follow the [bootstrap guide](docs/bootstrap.md): sign in, supply PAT or App
credentials, and run `bash scripts/bootstrap.sh apply`.
The script discovers the repository/public IP and uses Terraform defaults;
no config file is required. Native `TF_VAR_*` or an optional vars file override
settings. App credentials take precedence over PAT when present.
There is no authentication-mode switch.

**Expected:** `Bootstrap complete`, with state, identities, Key Vault and protected
GitHub environments ready, **not AKS**. Keep `.local/` for recovery.

Preview, deployment, demo runs and teardown all use the **selected GitHub
Environment** (`demo` by default), giving one operations history per environment.
There are **no manual approval gates**; only `main` can use them.

### 2. Deploy AKS and the platform

```bash
gh workflow run deploy.yml --ref main \
  --field environment=demo --field action=deploy
```

The workflow previews and then automatically applies its saved plan.
Wait for the run to succeed. Terraform provisions AKS; Flux installs
ARC, the private cache, benchmark Jobs and Prometheus/Grafana at that commit.

### 3. Run the demo

```bash
gh workflow run demo.yml --ref main --field environment=demo
```

This runs unchanged Super-Linter and official
Buildx/build-push actions, followed by controlled in-cluster pulls. Both demo
jobs must pass; inspect the `aks-pull-evidence` artifact. Grafana visualizes the
results but cannot replace the performance gate.

### 4. Tear down the billable demo

```bash
gh workflow run teardown.yml --ref main \
  --field environment=demo \
  --field confirm_resource_group="$(jq -er '.demo.AZURE_RESOURCE_GROUP' .local/environments.json)"
```

Confirm the workflow succeeds. Bootstrap state/identities/vault survive for the
next demonstration and retain small costs. Automatic nightly **02:00 UTC**
teardown is also enabled; it can interrupt a demo and is not a billing guarantee.
It targets **every bootstrapped environment**, not just `demo`.

Alternatively, dispatch these workflows from the GitHub Actions UI. After
bootstrap, no local Kubernetes cluster, `kubectl` or manual Helm is required.
See the [workflow guide](docs/quickstart.md) for previews, reruns, troubleshooting
and permanent bootstrap removal. Developers can also
[inspect the deployed cluster with kubectl](docs/quickstart.md#optional-inspect-aks-with-kubectl).

**Validate** is development CI, not an operator setup step. PRs run offline
checks on GitHub-hosted runners, never customer runners or Azure credentials.

## What this demonstrates

- Entra/OIDC, a main-only environment, private saved plans, bounded delegated RBAC,
  restricted AKS API access, network/admission policies and Key Vault delivery.
- Public GHCR image pulls transparently routed through a verified-TLS cache,
  with native per-object inactivity and soft size-based eviction.
- General cache policy: **1 TB decimal logical allocation / 30 days inactive**.
  The explicit inexpensive deployment profile is **20 GB / 32 Gi PVC**.
- Five upstream/warm pairs must show **90% fewer upstream layer bytes in every
  pair**, lower median latency, non-regressing p95 and a majority of faster pulls.
  Successful linting or a node-local image hit cannot pass the gate.

### Which registries are cached?

**Only public `ghcr.io` images use the shared cache**, for both Kubernetes action
Pods and BuildKit builds. Docker Hub (`docker.io`), Quay (`quay.io`), MCR and other
registries are pulled directly, without this shared cache. Normal node/BuildKit
local caching can still apply.

This is not a catch-all registry proxy. Private GHCR images are outside the
demo's supported scope. See [registry boundaries](docs/decisions.md#transparent-public-ghcr-caching).

## Boundaries and costs

The bounded profile has **two D4s_v5 system VMs and one warm D4ds_v5 runner VM**,
scaling to two runner VMs. Runner VMs use local-SSD ephemeral OS disks so image
layers unpack faster. ARC keeps zero idle runner Pods, not zero VMs.
This footprint is **per deployed environment**; extra environments multiply costs.
Disks, networking and a vault private endpoint also cost money. Budget alerts
are not a spending cap; review prices and destroy resources after use.

This is a single-zone, single-replica **demo, not an HA reference deployment**.
Only public GHCR images are covered; private-image authorization is not claimed.
NGINX rebuilds its inactivity index after a full restart: the policy is not a
durable image-level last-pull clock. See [cache semantics](docs/decisions.md).
Grafana and Prometheus are private cluster services, not public dashboards.
ARC's native Key Vault integration is upstream **public preview** for both App
and PAT; review the [authentication limits](docs/prerequisites.md#c-github-authentication-and-environments).
Buildx connects through the authenticated Kubernetes API to one named builder
Pod, not a Docker socket or public build endpoint. The build is not pushed.
Demo runner/job Pods and the BuildKit worker allow **all outbound traffic**,
including any internet port and private/link-local destinations. Inbound access
remains restricted; controller, cache and benchmark isolation is unchanged.
Use only trusted workflows and review egress restrictions before production use.
The supported AKS API is accessed with temporary CI `/32` allowlisting and
Entra authentication, not Run Command or local admin certificates.

Local tests do not prove Azure bootstrap, live GitHub authentication or AKS performance.
The first operator deployment and both demo jobs must pass before presenting a
customer result. See [evaluation and evidence](docs/evaluation.md),
[architecture decisions](docs/decisions.md) and
[interrupted-run recovery](docs/bootstrap.md#interrupted-operations).
