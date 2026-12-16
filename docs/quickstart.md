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
resources and lean Prometheus/Grafana from `main` and keeps following it.
The workflow waits for reconciliation and actual platform readiness.
No separate plan dispatch, secret import or Helm command is required.
For a preview without applying, select `action=plan`. Planning uses the same
write-capable environment identity; it is not a read-only permission boundary.

While waiting, the deployment logs print pending Helm release conditions every
minute. Schema/install errors need a code fix, not a longer timeout. Cache-size
substitution includes explicit string quotes because Kustomize removes ordinary
YAML quotes before Flux substitutes numeric values. Push fixes to `main`;
Flux applies them within about five minutes without another Deploy run.
DNS policies permit CoreDNS Pods and AKS LocalDNS on TCP/UDP 53 only. A
demo-namespace-scoped Cilium policy permits `169.254.10.11/32` and the node's
`host` entity, which an ordinary `ipBlock` cannot select.
The production cache likewise permits Cilium node identities on TCP 8443 so
node/containerd traffic is not rejected by the Pod's ingress policy.
The routing DaemonSet creates the containerd hosts directory
when absent, then verifies containerd actually uses it before installing its
dedicated GHCR configuration.

**Cost boundary per deployed environment:** two D4s_v5 system VMs plus one warm D4ds_v5 runner VM,
scaling to two; disks, cache storage, private endpoint and outbound networking.
Allow 8 DSv5 plus 8 DDSv5 vCPUs, and 4 more for upgrade surge. Zero idle ARC runner Pods does
not mean zero VMs. The demo profile uses a 20 GB cache target and 32 Gi PVC,
not the general 1 TB default; it is single-replica, not HA. Monitoring and the
isolated benchmark cache also consume memory and storage within this footprint.

The default monthly budget alerts at 80%/100% of 100 billing-currency units.
**It is not a spending cap.** Review [cost and capacity prerequisites](prerequisites.md)
before deploying.

### Optional: inspect AKS with kubectl

After Deploy succeeds, use these steps to inspect pods from an operator shell.
This is optional; the demo itself runs in GitHub Actions. You need Azure CLI,
`jq`, `base64`, [kubelogin](https://learn.microsoft.com/azure/aks/kubelogin-authentication),
and [kubectl](https://kubernetes.io/docs/tasks/tools/) within one minor version
of the cluster.

**1. Select the cluster.** Sign in with `az login`, select the bootstrap
subscription with `az account set --subscription "YOUR_SUBSCRIPTION_UUID"`,
then run this block in the same Bash shell. Change `RG` if your workload
resource group is not `arcdemo-demo`; do not use the state resource group.
The cluster name is the workload resource group followed by `-aks`.

```bash
RG="arcdemo-demo"
CLUSTER="${RG}-aks"
unset CLUSTER_ID
SUBSCRIPTION_ID="$(az account show --query id -o tsv)" &&
[[ -n "$SUBSCRIPTION_ID" && -n "$RG" && -n "$CLUSTER" ]] &&
CLUSTER_ID="$(az rest --method get \
  --url "/subscriptions/$SUBSCRIPTION_ID/resourceGroups/$RG/providers/Microsoft.ContainerService/managedClusters/$CLUSTER?api-version=2025-04-01" \
  --query id -o tsv)" &&
[[ -n "$CLUSTER_ID" ]] &&
printf 'Selected cluster: %s\n' "$CLUSTER_ID"
```

Confirm the printed subscription, resource group and cluster are correct. If
the command fails or prints no cluster, fix the subscription/name or deploy the
environment before continuing. Use this same shell for the remaining steps.

**2. Get a kubeconfig.** This uses the
[cluster-user credential API](https://learn.microsoft.com/en-us/rest/api/aks/managed-clusters/list-cluster-user-credentials?view=rest-aks-2025-04-01)
at a supported API version, avoiding Azure CLI's
`InvalidApiVersionParameter` error. It writes a new private kubeconfig and
does not overwrite an existing one.

```bash
if [[ -z "${CLUSTER_ID:-}" ]]; then
  printf '%s\n' 'ERROR: Run step 1 in this shell first.' >&2
  false
else
  mkdir -p "$HOME/.kube" &&
  CONFIG_DIR="$(mktemp -d "$HOME/.kube/aks-demo.XXXXXXXX")" &&
  (
    set -o pipefail
    umask 077
    az rest --method post \
      --url "${CLUSTER_ID}/listClusterUserCredential?api-version=2025-04-01&format=exec" |
      jq -er '.kubeconfigs[0].value | select(type == "string" and length > 0)' |
      base64 -d > "$CONFIG_DIR/config"
  ) &&
  kubelogin convert-kubeconfig --login azurecli --kubeconfig "$CONFIG_DIR/config" &&
  kubectl --kubeconfig "$CONFIG_DIR/config" config current-context &&
  export KUBECONFIG="$CONFIG_DIR/config" &&
  printf 'KUBECONFIG=%s\n' "$KUBECONFIG"
fi
```

Credential download requires permission to list cluster-user credentials,
such as **Azure Kubernetes Service Cluster User Role**. Local admin accounts
are disabled; do not use `--admin`. Save the printed kubeconfig path: the
export only applies to this shell. In a new shell, export that path as
`KUBECONFIG`.

**3. Test access.**

```bash
kubectl get pods -A
```

- **Pods are listed:** access works. For a queued demo, inspect
  `kubectl get pods -n arc-system` and `kubectl get pods -n arc-runners`.
  Zero idle runners is normal; check events and controller/listener logs for a
  persistently queued job, and redact credentials before sharing logs.
- **`Forbidden`:** the account can reach AKS but lacks Kubernetes authorization.
  Follow step 4 below.
- **Timeout:** compare this shell's public IPv4 with the AKS API allowlist:

  ```bash
  curl -4fsS https://api.ipify.org; printf '\n'
  az rest --method get --url "${CLUSTER_ID}?api-version=2025-04-01" \
    --query properties.apiServerAccessProfile.authorizedIPRanges -o json
  ```

  If the IP is not covered, follow the
  [IP-change bootstrap rerun](bootstrap.md#when-your-public-ip-changes), then
  run Deploy for the environment. That procedure changes Azure/GitHub settings
  and replaces all operator CIDRs. A timeout with an allowed IP can also mean
  a transient or local network issue. Pod NetworkPolicies do not control access
  to the AKS API.

- **`localhost:8080`:** no usable kubeconfig is selected. Repeat step 2 in
  this shell or export the previously printed path.

**4. Grant the Kubernetes access you need.** Azure Owner and the CI identity
do not automatically grant your user Kubernetes access. Ask an administrator
to grant **Azure Kubernetes Service RBAC Reader** at the cluster scope for
read-only inspection. First inspect your direct, inherited and group-based
assignments in the same shell:

```bash
if [[ -z "${CLUSTER_ID:-}" ]]; then
  printf '%s\n' 'ERROR: Run step 1 in this shell first.' >&2
  false
else
  USER_ID="$(az ad signed-in-user show --query id -o tsv)" &&
  [[ -n "$USER_ID" ]] &&
  az role assignment list --assignee "$USER_ID" --scope "$CLUSTER_ID" \
    --include-inherited --include-groups \
    --query "[?contains(roleDefinitionName, 'Azure Kubernetes Service RBAC')].[roleDefinitionName,scope]" \
    -o table
fi
```

If no suitable role already applies and you can create role assignments,
explicitly grant the Reader role:

```bash
if [[ -z "${CLUSTER_ID:-}" ]]; then
  printf '%s\n' 'ERROR: Run step 1 in this shell first.' >&2
  false
else
  USER_ID="$(az ad signed-in-user show --query id -o tsv)" &&
  [[ -n "$USER_ID" ]] &&
  az role assignment create \
    --assignee-object-id "$USER_ID" --assignee-principal-type User \
    --role "Azure Kubernetes Service RBAC Reader" --scope "$CLUSTER_ID"
fi
```

This changes Azure permissions. Don't create a duplicate assignment. If
assignment creation is denied, use an identity with
`Microsoft.Authorization/roleAssignments/write` at that scope (activate PIM
if required). Wait up to five minutes for propagation, then retry step 3. If
`Forbidden` persists, check the identity, role scope, deny assignments and
policies.

The Reader role does not grant node listing, Secret access or workload changes.
Node listing needs a separate role with the
`Microsoft.ContainerService/managedClusters/nodes/read` data action.

**To retrieve the Grafana password**, Reader is not enough. Avoid the built-in
**Azure Kubernetes Service RBAC Writer** role: although it allows Secret
access, it also allows broad writes and running Pods as any ServiceAccount in
the namespace. Instead, an administrator can create this custom role once per
subscription. It grants only Secret reads; the assignment below limits those
reads to the `monitoring` namespace. Role-definition creation requires
`Microsoft.Authorization/roleDefinitions/write`.

```bash
if [[ -z "${CLUSTER_ID:-}" ]]; then
  printf '%s\n' 'ERROR: Run step 1 in this shell first.' >&2
  false
else
  SUBSCRIPTION_ID="$(az account show --query id -o tsv)" &&
  [[ -n "$SUBSCRIPTION_ID" ]] &&
  (
    set -e
    ROLE_FILE="$(mktemp)"
    trap 'rm -f "$ROLE_FILE"' EXIT
    cat >"$ROLE_FILE" <<EOF
{
  "Name": "AKS Monitoring Secret Reader",
  "Description": "Read Kubernetes Secrets in an assigned AKS namespace.",
  "Actions": [],
  "NotActions": [],
  "DataActions": [
    "Microsoft.ContainerService/managedClusters/secrets/read"
  ],
  "NotDataActions": [],
  "AssignableScopes": ["/subscriptions/$SUBSCRIPTION_ID"]
}
EOF
    az role definition create --role-definition "@$ROLE_FILE"
  )
fi
```

Create the role definition only once; if it already exists, skip that block.
The signed-in user can then create the namespace-scoped assignment if allowed,
or ask an administrator to do so:

```bash
if [[ -z "${CLUSTER_ID:-}" ]]; then
  printf '%s\n' 'ERROR: Run step 1 in this shell first.' >&2
  false
else
  USER_ID="$(az ad signed-in-user show --query id -o tsv)" &&
  [[ -n "$USER_ID" ]] &&
  az role assignment list --assignee "$USER_ID" \
    --scope "${CLUSTER_ID%/}/namespaces/monitoring" \
    --include-inherited --include-groups \
    --query "[?roleDefinitionName == 'AKS Monitoring Secret Reader'].[roleDefinitionName,scope]" \
    -o table
fi
```

If that check shows no applicable assignment, create it:

```bash
[[ -n "${CLUSTER_ID:-}" ]] || {
  printf '%s\n' 'ERROR: Run step 1 in this shell first.' >&2
  exit 1
}
USER_ID="$(az ad signed-in-user show --query id -o tsv)"
[[ -n "$USER_ID" ]] || {
  printf '%s\n' 'ERROR: Could not resolve the signed-in user.' >&2
  exit 1
}
az role assignment create --assignee-object-id "$USER_ID" \
  --assignee-principal-type User --role "AKS Monitoring Secret Reader" \
  --scope "${CLUSTER_ID%/}/namespaces/monitoring"
```

This is a separate Azure permission change. Wait up to five minutes for
propagation, then retrieve only the named Grafana Secret (no need to list
Secrets):

```bash
set -o pipefail &&
kubectl -n monitoring get secret kube-prometheus-stack-grafana \
  -o jsonpath='{.data.admin-password}' | base64 --decode &&
printf '\n'
```

The password is printed in your terminal; keep it private and do not paste it
into chat or logs. If access remains `Forbidden`, verify the role definition,
namespace scope, signed-in identity, deny assignments and policies.

[Private Grafana access](evaluation.md#private-grafana-access) also requires
additional permissions. Manual role assignments are not managed by this
project; verify access after nightly teardown/redeploy and remove them when no
longer needed.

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

Flux deploys every push to `main`, so protect that branch. Run Deploy again
only for Azure/Terraform changes. The benchmark waits up to 35 minutes for
Flux to apply the run's commit, then measures; pushing to `main` during a
benchmark can change the platform mid-run.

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
