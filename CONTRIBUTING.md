# Contributing

Read [architecture](docs/decisions.md) and [acceptance](docs/evaluation.md).
Keep changes focused; never commit credentials, local subscription inputs or
generated cluster artifacts.

## Validate

Run the same pinned Super-Linter locally (Docker required):

```bash
bash scripts/lint.sh
bash scripts/lint.sh --fix
```

`--fix` applies supported native fixes, then checks again. Review the diff, fix
remaining findings manually, and repeat until green. Check mode is read-only.
Tools need internet access for public schemas, rules and vulnerability databases;
containers receive only a temporary source snapshot, not the checkout, original
Git metadata, ignored files or host runtime socket. Untracked nonignored source
is included; symlinks are rejected rather than followed. Never put secrets in source.
Fixes update existing source files only and abort copyback if those files changed
during lint. No generated files are copied back. Temporary snapshots are removed on exit.
The lint script declares its image pin explicitly, independently of build fixtures.
The demo's self-contained Buildx fixture lives in `tests/fixtures/buildkit`;
its build context contains no local bootstrap state or credentials.
Raw Helm templates are excluded from generic YAML parsing. The lint entrypoint
also renders **every** chart and scans its manifests with Trivy, using the same
pinned tool image and exact-path exceptions as CI and the ARC demo. This avoids
Trivy's nested-chart discovery limit. Local/generated files are excluded.
The cache render test also loads its configuration with the pinned NGINX/njs image,
using Docker and OpenSSL, to catch JavaScript syntax unsupported by njs.
Local lint, CI validation and the main-only demo check the full codebase.

```sh
shellcheck scripts/bootstrap.sh scripts/bootstrap/*.sh .github/scripts/*.sh platform/cache/*.sh tests/*.sh
bash tests/ci-azure.sh
node --test tests/*.test.js
bash tests/benchmark-meter-unit.sh
bash tests/benchmark-mtls.sh
terraform fmt -check -recursive infra
terraform -chdir=infra/bootstrap init -backend=false -lockfile=readonly
terraform -chdir=infra/bootstrap validate
terraform -chdir=infra/bootstrap test
terraform -chdir=infra/environment init -backend=false -lockfile=readonly
terraform -chdir=infra/environment validate
terraform -chdir=infra/environment test
helm lint platform --set arc.identityClientId=identity --set arc.keyVaultName=vault \
  --set arc.tenantId=tenant --set arc.certificateVersion=version
helm lint platform/registry-cache --set-file meterCode=platform/benchmark/meter.js
helm lint platform/benchmark
helm lint platform/benchmark-arc platform/buildkit platform/observability
kubectl kustomize platform/gitops > /dev/null
bash tests/platform.sh
bash tests/registry-cache/render.sh
```

Terraform uses native mocked-provider tests, not generated fake CLIs. PR
validation runs on GitHub-hosted runners without Azure credentials.
Real origin/runtime tests are opt-in and must use owned, disposable resources.
Never alter shared host runtimes, trust stores or images.
For server-side ARC admission checks, create a fresh kind cluster named
`arc-hook-check` with a separate `KUBECONFIG`, then run
`bash tests/arc-hook-admission.sh`. It admits the hook's Pod/Job and rejects
secret mounts, host paths and privileged Jobs. Never adopt an existing cluster;
remove only the test cluster you created when finished.

## Keep the design small

- Terraform owns Azure/GitHub; Flux/Helm owns Kubernetes. No second installer.
- Bootstrap is the operator entrypoint. Internal CI shell is limited to exact
  saved plans, leases, fresh authentication, restricted API access and cleanup.
- Benchmarks execute inside AKS. Keep custom code only where standard tools
  cannot supply exact workload execution, byte accounting or acceptance.
- Use dependency-free JavaScript and native Node tests for measurement code;
  no artificial npm project, general-purpose framework or Python orchestration.
- Preserve failed/missing measurements as failures. No weaker thresholds,
  silent fallbacks, larger VMs or node-local hits to make a demonstration green.
- Document limitations and distinguish offline/local verification from AKS
  acceptance. Include actual test commands/results in pull requests.

## Dependency updates

Verify official releases, immutable action/image pins and Terraform lockfiles.
Dependabot covers Actions, Terraform, devcontainers and supported chart/image
manifests. Review Flux release pins and workflow CLI inputs explicitly.
Azure manages the Flux extension's supported Stable release; application charts
remain pinned. Repeat runner-hook, cache and benchmark compatibility tests
before accepting runtime updates. Never auto-merge those updates.

Report vulnerabilities privately through GitHub security reporting when
available; never include credentials in issues.
