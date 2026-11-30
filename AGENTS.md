# Agent guidance

- Read [the overview](README.md) and [architecture decisions](docs/decisions.md) before changing
  the architecture.
- Preserve the operator flow: bootstrap once, then GitHub Actions deploys AKS
  with ARC/cache, runs the demo on AKS, and tears it down. Local kind is only
  for developer tests, not the demo or a substitute for AKS acceptance.
- Workload runners use the current official image's **volume-backed Kubernetes hooks**.
  Never substitute DinD, patch actions, or rewrite upstream image references.
  The separate benchmark trigger runner executes only the Node client, without
  container hooks or Kubernetes API permissions; keep its namespace isolated.
- No cloud resources, role assignments, GitHub changes or paid services without
  an explicit operator deployment. Read-only discovery and isolated local tests
  are fine. Never modify shared Docker/containerd configuration or CA trust.
- Keep credentials out of Git, Terraform state, plans, Helm values and logs.
  Deliver App credentials or a PAT from Key Vault, not
  CI arguments. Never reuse the operator/workflow token as ARC authentication
  automatically or fall back between App and PAT on failure. Use native `TF_VAR_*`
  for Terraform settings and `ARC_DEMO_GH_*` for runner credentials. Bootstrap
  discovers unset repository/public-IP inputs; explicit vars files override env/defaults.
  Infer authentication with App credentials before PAT,
  require complete App settings, and keep the setup recipe in `docs/bootstrap.md`.
  Use exact environment-scoped GitHub OIDC subjects.
- Keep deployment permission away from jobs that execute repository content.
  No untrusted fork/PR code on customer runners.
- Pin versions and action commit SHAs; verify upstream releases before updates.
  Recheck the bundled hook entrypoint contract after runner updates.
- Pull performance is an acceptance gate. Never claim acceleration from a local
  image hit, a different image, missing upstream-byte measurements, or job
  success alone. Never change a failing gate to make the demo pass.
- Prefer supported native cache GC. Do not delete live cache files externally.
- Use Terraform for Azure/GitHub setup and Flux/Helm for Kubernetes lifecycle.
  Flux continuously deploys `main`; Deploy manages Azure and the Flux
  configuration only. Do not add a competing installer.
  All lifecycle/demo operations share one main-only GitHub Environment per
  workload, without approval gates. Preserve that unified history and do not
  describe the shared lifecycle identity as read-only for preview.
  Honor every bootstrap-managed target, isolate ARC runner names by environment,
  and preserve nightly teardown of all targets with independent failure handling.
  Resolve the target matrix only in teardown; deploy/demo use their input directly.
  Bootstrap is the only operator-facing script; retain internal Bash only for
  necessary cloud safety and node configuration, not benchmark orchestration.
- Run controlled benchmarks as isolated in-cluster Jobs. Use exact raw bytes
  and timings for the mandatory gate; Prometheus/Grafana visualize results.
  Never replace measured acceptance with sampled network rates or dashboards.
- Hold the Azure lifecycle lease across deployment/teardown transactions.
  Flux reconciles in-cluster; benchmarks use their own namespace-local run lock.
  Never replace it with a workflow-wide concurrency group: queued ARC work or
  scheduling can otherwise block nightly teardown. Never automatically break locks.
- Access AKS with Entra and a temporary single-host API allowlist entry; restore
  operator CIDRs on exit. Never use AKS Run Command for CI automation.
- Preserve existing user changes and use narrowly scoped cleanup.
- Keep runtime measurement code dependency-free JavaScript with native Node
  tests. Do not create an artificial npm/Prettier demo or replace scripts with
  equivalent inline YAML shell merely to reduce the file count.
- Document script dependencies, usage, side effects and failures inline; provide
  `--help` on operator scripts and explain non-obvious safety/measurement logic.
- Run the native benchmark tests, Terraform tests and chart/Kustomize checks
  documented in `CONTRIBUTING.md`. Live runtime tests are developer-only and
  opt-in; they never replace actual AKS acceptance.
  For repository linting, run `bash scripts/lint.sh --fix`, fix remaining
  findings, and repeat `bash scripts/lint.sh` until green. Never weaken checks
  or add exclusions just to hide a finding; preserve Helm-aware validation.
- Keep docs short and distinguish implemented, tested, and pending work.
- Use native Terraform tests for infrastructure. Do not generate fake CLI
  scripts to simulate Azure/Terraform; live orchestration needs integration tests.
