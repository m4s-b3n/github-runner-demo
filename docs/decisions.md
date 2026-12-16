# Architecture decisions

## One owner for each layer

- **Terraform:** Azure state, identities, GitHub environments, AKS and the
  Microsoft Flux extension/configuration.
- **Flux + Helm:** certificates, ARC, cache, benchmark resources and monitoring.
  Flux follows the protected `main` branch: pushes deploy within minutes
  without a Deploy run. The benchmark refuses to start until Flux reports the
  requested commit applied and Ready. With a single operator, no measurement
  freeze is enforced; pushing during a benchmark can change the platform mid-run.
- **GitHub Actions:** protected deployment, representative ARC workloads,
  controlled benchmark execution and teardown.
- **Prometheus/Grafana:** bounded telemetry and dashboards. They do not generate
  pulls or replace the exact performance acceptance result.

The four-stage operator flow is bootstrap -> deploy -> demo -> teardown.
No local cluster is required. Kind is exclusively a developer test tool.
Helmfile and imperative platform installers are intentionally not retained.
Bootstrap discovers unset repository/public-IP inputs and uses Terraform's
static defaults; an explicit vars file overrides native `TF_VAR_*` settings.
Resolved nonsecret inputs are retained locally for retries and cleanup.

## One GitHub Environment per workload

Preview, deployment, demo execution and teardown all report to the selected
bootstrap-managed environment (`demo` by default), with
`main`-only deployment restrictions and no required reviewers/wait timer.
This gives one operation history and keeps nightly cleanup unattended.
The lifecycle jobs share one environment-scoped Azure identity with the combined
required permissions. Preview remains a non-applying operation, not a read-only
security boundary. Workload/benchmark jobs do not receive Azure OIDC permission.
Private saved-plan validation, scoped RBAC and mutation leases remain in place.
Bootstrap publishes the complete target list as a repository variable.
Deploy and demo use their environment input directly. Only teardown needs a
target-resolution job: one selected target for manual runs, all targets nightly.
Flux and workflows use `arc-workload-<environment>` and
`arc-benchmark-<environment>` runner names so separate clusters cannot consume
each other's jobs. Nightly teardown fans out over every bootstrapped target;
all configured environments are disposable, even if named `staging`.

## GitHub authentication

GitHub App authentication remains recommended; a repository-scoped PAT is
supported for a quicker start. Bootstrap infers authentication from
`ARC_DEMO_`-prefixed credentials: App settings take priority and must be complete;
otherwise it requires a PAT. There is no mode switch. Bootstrap verifies
real runner-registration permission and imports either credential shape into
the same Key Vault secret. Operator/provider tokens remain separate; secrets
never pass through Terraform or Helm and authentication never falls back.
Both modes retain ARC's native external-vault integration, which GitHub
currently labels public preview; this remains a production-readiness limitation.

## Transparent public GHCR caching

Configure containerd's registry-specific mirror, not action image names.
An NGINX/njs frontend caches immutable digest-addressed responses; mutable tags
bypass caching. A TLS origin relay handles anonymous GHCR authentication,
verified CDN redirects and exact upstream byte accounting.

The containerd hosts configuration and BuildKit mirror target **`ghcr.io` only**;
the cache's upstream and authentication flow are also GHCR-specific.
Docker Hub, Quay, MCR and other registries use their normal direct pull paths,
not this shared cache. Ordinary node/BuildKit local caching is separate.
Adding another registry requires its own routing/authentication and cache/performance
validation; it is not enabled by allowing outbound internet access.

The cache uses native NGINX eviction, not external filesystem deletion:

- General profile: 1 TB decimal target, 30 days inactive.
- Small AKS demo: 20 GB target on a 32 Gi PVC.
- `max_size` is an asynchronous **soft target**, not a hard disk quota.
  Concurrent/in-flight fills require free space.
- Inactivity is **per HTTP object**, not an OCI image graph. Node-local hits do
  not touch the cache. A full NGINX restart rebuilds its in-memory access index,
  giving existing objects a new inactivity grace period. It is not durable
  image-level last-pull retention.
- Public content cached earlier is not reauthorized on hits. Private images,
  automatic root-CA rotation and cache high availability are outside this demo.

Premium SSD v2 avoids the low baseline throughput of a small Premium v1 disk.
The deployment is single-zone/single-replica; it is not an HA reference design.

Cold image pulls on runner nodes cover more than the transfer time. In the AKS
proof, the cache delivered 1.9 GB Super-Linter in roughly 15 s, but the pull
took about 84 s. Most of the remaining time is local decompression/unpack.
Runner nodes therefore use 4-vCPU `Standard_D4ds_v5` VMs with ephemeral OS
disks on local SSD, which host containerd's image store. Changing either
forces a runner pool replacement. Containerd's parallel unpack settings are not
pursued: AKS exposes no supported containerd configuration, and the demo edits
only the `ghcr.io` hosts file. Lazy pulling (eStargz, SOCI, Nydus, Artifact
Streaming) needs converted images or snapshotters, so it is not transparent and is excluded.
Cache disk throughput stays at 125 MB/s until the benchmark `timing` split shows
that layer transfer dominates. StorageClass parameters are immutable, so raising
the throughput requires recreating the class/PVC or using a `VolumeAttributesClass`.
Not pre-pulling images is a requirement: job images are not known in advance.

### Why not the evaluated alternatives?

| Option             | Reason not selected                                                                    |
| ------------------ | -------------------------------------------------------------------------------------- |
| Spegel             | Peer sharing does not provide an independent persistent retention/size policy          |
| Dragonfly          | Tested peer uploads did not refresh the native inactivity timestamp                    |
| Harbor / Zot       | Evaluated last-access/OCI-index eviction semantics did not satisfy the required policy |
| Distribution proxy | Tested TTL eviction could remove shared blobs during other image pulls                 |
| Managed ACR        | Not the requested node-close, in-cluster cache                                         |

These are decisions about this demo's requirements, not general product ratings.
Local experiments do not establish AKS performance.

## Official ARC execution model

Use the official runner's volume-backed Kubernetes hooks. This preserves a
Docker action image's ENTRYPOINT, including unchanged Super-Linter.
A job container is required. Do not patch actions, substitute DinD, or expose
the node's Docker/containerd socket to runner jobs.

The separate `arc-benchmark-<environment>` trigger runner executes the Node client directly,
without a job container or Kubernetes hooks. Its namespace is isolated from
platform credentials; its projected token authorizes only the fixed benchmark
trigger, not Kubernetes API access.

Kubernetes-mode runners are **not Docker Engine**: plain `docker run`, Compose
and Dockerfile-based actions are not supported. Official Buildx/build-push
actions connect to the rootless BuildKit Pod through Kubernetes authentication
and Pod-specific exec RBAC; no public daemon or host socket is exposed.
The demo builds from the unchanged Super-Linter reference without pushing.
Its successful build is a separate compatibility requirement, not evidence
that the pull-performance gate passed.
Rootless user-namespace mapping needs `SETUID`/`SETGID`, privilege escalation
and unconfined AppArmor/seccomp profiles. The dedicated namespace admits only
the pinned builder Pod, with no host volumes or service-account token.
Its shared daemon/no-process-sandbox worker is for trusted repository builds,
not mutually untrusted tenants.

## Measurement and security boundaries

Demo workload runner/job Pods and the rootless BuildKit worker allow all egress
so actions and builds can reach arbitrary dependency services and ports.
This includes private/link-local destinations; it is not an exfiltration or
metadata-access boundary. Inbound isolation, RBAC and admission checks remain.
Controllers, cache services and benchmark/trigger namespaces retain their
restricted policies; receiver isolation must still prevent unmetered pulls.

Fresh receiving runtimes have isolated stores/sockets; host images are never
purged. Exact transfer-body accounting and CRI pull-completion timings drive
the [gate](evaluation.md), not sampled network graphs or successful linting.
The baseline uses the same instrumented origin relay, so includes forwarding
overhead.

Ordinary ARC workloads have no Azure deployment permission or benchmark
privileged-runtime permission. Benchmark execution is trusted platform code,
with namespace-scoped orchestration and narrowly scoped node reads.

Azure deployment uses exact environment-scoped OIDC, a private checksum/commit/
run-bound saved Terraform plan, and a blob lease across cloud mutations.
Queued jobs hold no lease. Nightly teardown may interrupt a demo.
Hosted lifecycle CI uses Entra and a temporary single-host API allowlist;
it restores operator CIDRs on exit. Hard runner loss needs
[explicit recovery](bootstrap.md#interrupted-operations).

## Sources

- [Azure Flux integration](https://learn.microsoft.com/azure/azure-arc/kubernetes/conceptual-gitops-flux2)
- [Flux Helm releases](https://fluxcd.io/flux/components/helm/helmreleases/)
- [Official volume-backed runner hooks](https://github.com/actions/runner-container-hooks/tree/v0.7.0/packages/k8s)
- [Containerd registry configuration](https://github.com/containerd/containerd/blob/main/docs/hosts.md)
- [NGINX cache semantics](https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_cache_path)
