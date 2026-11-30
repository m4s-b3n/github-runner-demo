# Workflow guide: bootstrap -> deploy -> demo -> teardown

The operator flow has four stages. Bootstrap includes credential import and
GitHub environment configuration; Deploy includes Terraform preview,
apply and platform installation. Neither needs a separate setup workflow.

**This is an AKS demo, not a local Kubernetes setup.** Only initial bootstrap
uses an authorized operator shell. Deployment, the demo workload and pull
measurements, and teardown run through GitHub Actions against Azure.
Docker/kind and local Helm/Kubernetes commands are developer testing tools,
not prerequisites for those three workflows.

Before starting, push the reviewed repository to `main` and complete the
[checkable prerequisites](prerequisites.md): Azure/GitHub permissions, local
tools, and either [create an ARC PAT](prerequisites.md#pat-setup-fastest-start)
or [create/install the ARC GitHub App](prerequisites.md#app-setup-and-a-real-permission-check).
Use the documented permissions; an App PEM must stay outside the checkout.

## 1. Bootstrap — operator shell, once

Follow the [bootstrap recipe](bootstrap.md) to sign in, supply credentials,
and run `bash scripts/bootstrap.sh apply`. No config file is
required. Use native `TF_VAR_*` or an optional vars file for Terraform settings;
runner credentials use `ARC_DEMO_GH_*` and App takes precedence over PAT.
Repository selection, the operator's **public egress IPv4 `/32`** and the remaining
demo settings have defaults. That IP controls inbound vault/AKS API access,
not runner egress. Keep the saved config and recovery files.

All operations use the selected GitHub Environment (`demo` by default), restricted to `main`, with no
required reviewers or wait timer. Its deployment history records previews,
deployments, demo jobs and teardown together.
Nightly teardown of **all bootstrapped environments** is enabled automatically.
See [multiple environments](bootstrap.md#multiple-environments) to configure more.
Bootstrap selects a currently
available stable AKS version for the configured Azure region.

**Expected:** bootstrap reports completion, with no AKS resources created.
An authentication, unsupported GitHub protection, RBAC propagation or firewall
error is a failure to resolve, not bypass. Rerun after correcting it; preserve
the local recovery files. See [bootstrap safety and recovery](bootstrap.md).

## 2. Deploy — manual workflow

In **GitHub → Actions → Deploy environment → Run workflow**, select `main`,
the desired bootstrapped environment and `action=deploy`. Examples below use `demo`.

Optional CLI equivalent (only dispatches the GitHub workflow):

```bash
gh workflow run deploy.yml --ref main \
  --field environment=demo --field action=deploy
```

The hosted workflow previews and automatically applies that exact private saved
plan to provision AKS and the Microsoft Flux extension.
Flux deploys ARC, the private cache, benchmark
resources and lean Prometheus/Grafana from the selected deployment commit.
The workflow waits for reconciliation and actual platform readiness.
No separate plan dispatch, secret import or Helm command is required.
For a preview without applying, select `action=plan`. Planning uses the same
write-capable environment identity; it is not a read-only permission boundary.

While waiting, the deployment logs print pending Helm release conditions every
minute. Schema/install errors need a code fix, not a longer timeout. Cache-size
substitution includes explicit string quotes because Kustomize removes ordinary
YAML quotes before Flux substitutes numeric values. Push fixes to `main` and
dispatch a new deployment; rerunning the old run keeps its immutable commit.
DNS policies permit CoreDNS Pods and AKS LocalDNS on TCP/UDP 53 only. A
demo-namespace-scoped Cilium policy permits `169.254.10.11/32` and the node's
`host` entity, which an ordinary `ipBlock` cannot select.
The production cache likewise permits Cilium node identities on TCP 8443 so
node/containerd traffic is not rejected by the Pod's ingress policy.
The routing DaemonSet creates the containerd hosts directory
when absent, then verifies containerd actually uses it before installing its
dedicated GHCR configuration.

**Cost boundary per deployed environment:** two D4s_v5 system VMs plus one warm D2s_v5 runner VM,
scaling to two; disks, cache storage, private endpoint and outbound networking.
Allow 16 DSv5 vCPUs including upgrade surge. Zero idle ARC runner Pods does
not mean zero VMs. The demo profile uses a 20 GB cache target and 32 Gi PVC,
not the general 1 TB default; it is single-replica, not HA. Monitoring and the
isolated benchmark cache also consume memory and storage within this footprint.

The default monthly budget alerts at 80%/100% of 100 billing-currency units.
**It is not a spending cap.** Review [cost and capacity prerequisites](prerequisites.md)
before deploying.

### Optional: inspect AKS with kubectl

After Deploy succeeds, you can connect from an operator shell. This is not
required to run the demo. Install [kubectl](https://kubernetes.io/docs/tasks/tools/)
within one minor version of the cluster and
[kubelogin](https://learn.microsoft.com/azure/aks/kubelogin-authentication).
Sign in with `az login` and select the bootstrap subscription with
`az account set --subscription "YOUR_SUBSCRIPTION_UUID"`.

The public AKS API only accepts the configured operator public egress CIDRs.
Bootstrap defaults to the shell's detected public IPv4 `/32`; a VPN, proxy or
changed IP may use a different address. If needed, update the
[bootstrap CIDRs](bootstrap.md#reruns) and redeploy the environment.

Use the workload resource group for the selected environment (the example is
the default), not the state group. Fetch credentials into a new, isolated
kubeconfig so an existing config is not overwritten:

```bash
RG="arcdemo-demo"
CLUSTER="${RG}-aks"
mkdir -p "$HOME/.kube" &&
CONFIG_DIR="$(mktemp -d "$HOME/.kube/aks-demo.XXXXXXXX")" &&
export KUBECONFIG="$CONFIG_DIR/config" &&
az aks get-credentials --resource-group "$RG" --name "$CLUSTER" \
  --file "$KUBECONFIG" --format exec &&
kubelogin convert-kubeconfig --login azurecli --kubeconfig "$KUBECONFIG"
```

Fetching credentials requires Azure permission to list cluster-user credentials,
such as the **Azure Kubernetes Service Cluster User Role**. Local admin accounts
are disabled, so `--admin` cannot bypass Entra access. The exported `KUBECONFIG`
applies to this shell; the file persists at the printed path from `az` and can
be reused in another shell by exporting that path.

Kubernetes authorization is separate: Azure Owner and the CI identity's access
do not automatically give your user Kubernetes access. For read-only inspection,
ask an administrator to grant **Azure Kubernetes Service RBAC Reader** at the
cluster scope, or, if you are authorized to grant roles, explicitly run:

```bash
CLUSTER_ID="$(az aks show -g "$RG" -n "$CLUSTER" --query id -o tsv)" &&
USER_ID="$(az ad signed-in-user show --query id -o tsv)" &&
az role assignment create \
  --assignee-object-id "$USER_ID" --assignee-principal-type User \
  --role "Azure Kubernetes Service RBAC Reader" --scope "$CLUSTER_ID"
```

Then run `kubectl get pods -A`. New role assignments can take up to five
minutes to propagate; retry a `Forbidden` response after that interval. If it
persists, check the selected identity, role scope and any deny assignments or
policies. A timeout instead can indicate an unallowed egress IP.
`localhost:8080` typically means no usable kubeconfig was selected; check
`KUBECONFIG` and that the credential download succeeded.

The read-only role does not grant node listing (`kubectl get nodes`), Secret
access or permissions to change workloads. Node listing requires a separate
role with the `Microsoft.ContainerService/managedClusters/nodes/read` data
action. [Private Grafana access](evaluation.md#private-grafana-access) also
requires additional permissions. Cluster-scoped role assignments made manually
are not managed by this project; verify access after nightly teardown/redeploy
and remove assignments when no longer needed.

## 3. Demo — manual workflow

In **GitHub → Actions → Run demo → Run workflow**, select `main` and the same environment.
The workload runs on ARC runners in AKS; its benchmark step triggers controlled
pulls inside AKS, not on your workstation or a hosted measurement machine.

Optional CLI equivalent:

```bash
gh workflow run demo.yml --ref main --field environment=demo
gh run list --workflow demo.yml --limit 5
gh run watch YOUR_RUN_ID --exit-status
```

The workload checks unchanged Super-Linter and the
official Buildx/build-push actions against a scoped rootless builder, without
pushing an image. Success also requires the [measured pull-performance gate](evaluation.md).
Inspect the `aks-pull-evidence` artifact; green lint alone is not a performance
result. Local tests are not proof of AKS acceleration.
Optional [private Grafana access](evaluation.md#private-grafana-access) is
separate from the normal workflow and requires operator Kubernetes access.

The workflow commit must match the deployed commit. After changing `main`,
deploy the reviewed revision again before running its demo; the benchmark
rejects stale platform/client combinations.

A terminated benchmark can leave a fail-closed in-cluster run lock. Do not
delete it merely to retry: first confirm that the Job and its receivers have
stopped. Teardown/redeploy is the normal clean-reset path.

## 4. Teardown — manual or nightly

In **GitHub → Actions → Teardown environment → Run workflow**, select `main`
and the target environment. The confirmation defaults to `arcdemo-demo` for
the default bootstrap settings. Check it against `AZURE_RESOURCE_GROUP` in the
selected GitHub Environment and change it for a different environment or
prefix. Teardown fails if they do not match; do not use the state group.

Optional CLI equivalent:

```bash
gh workflow run teardown.yml --ref main \
  --field environment=demo \
  --field confirm_resource_group="$(jq -er '.demo.AZURE_RESOURCE_GROUP' .local/environments.json)"
```

Teardown also runs nightly at **02:00 UTC** for **every bootstrapped environment**,
without approval. Each target has its own job, identity and lifecycle lease;
a failed target does not cancel cleanup of the others. It removes the
billable demo infrastructure while preserving bootstrap storage, identities,
vault credentials and state for redeployment. The retained foundation still
has small storage/Key Vault costs. Nightly destruction can interrupt a demo.

Check the run and Azure inventory: GitHub schedules can be delayed or disabled,
and failed cleanup needs follow-up. Neither schedules nor budget alerts
guarantee that billing stops.

For permanent project removal, after workload teardown:

```bash
config=.local/bootstrap-resolved.tfvars.json
bash scripts/bootstrap.sh destroy "$config" \
  "$(jq -er .subscription_id "$config")" "$(jq -er .prefix "$config")"
```

This is optional decommissioning, not a fifth stage of the normal demo.
Never delete state or break locks to bypass a refusal.
