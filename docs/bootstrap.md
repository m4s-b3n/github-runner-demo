# Bootstrap: sign in and run

Run in **Bash from the repository root**; the devcontainer has the required tools.
You need Azure subscription/Entra provisioning rights and GitHub repository admin
access ([permission checklist](prerequisites.md)). The repository must be public.
Bootstrap creates the Azure/GitHub foundation, **not AKS**; no local cluster is needed.
Push reviewed code to `main` before dispatching workflows.

## 1. Sign in

Select the intended subscription; skip login commands if already signed in.
Bootstrap defaults to this Azure CLI selection and checks that any configured
`subscription_id` matches it.

```bash
az login
az account set --subscription "YOUR_SUBSCRIPTION_UUID"
gh auth login --hostname github.com
```

The GitHub CLI login must administer this repository so bootstrap can configure
its environments. This operator login is separate from the runner PAT/App below.

## 2. Supply runner credentials

Choose **one** option. Bootstrap detects the credentials automatically.
**App settings take precedence over PAT**: if any App setting is nonempty, all
three are required. Invalid/incomplete App credentials never fall back to PAT.
To switch from App to PAT, first unset the three App variables in your shell.

### PAT: quickest start

[Create a PAT](prerequisites.md#pat-setup-fastest-start) with an expiry:
fine-grained **Administration: Read and write** on this repository (preferred),
or classic **`repo`** scope. No App IDs or PEM are needed.
Paste the token only into this hidden prompt, never a shell command or chat:

```bash
read -rsp 'ARC runner PAT (hidden): ' ARC_DEMO_GH_PAT
printf '\n'
export ARC_DEMO_GH_PAT
```

### GitHub App: recommended for longer-lived setups

Skip this option when using PAT.
[Create/install the App](prerequisites.md#app-setup-and-a-real-permission-check),
then define its IDs and downloaded PEM path. Keep the PEM outside the checkout.

```bash
export ARC_DEMO_GH_APP_ID="YOUR_NUMERIC_APP_ID"
export ARC_DEMO_GH_APP_INSTALLATION_ID="YOUR_NUMERIC_INSTALLATION_ID"
export ARC_DEMO_GH_APP_KEY_FILE="$HOME/.config/arc-demo/github-app.pem"
chmod 600 "$ARC_DEMO_GH_APP_KEY_FILE"
```

## 3. Run bootstrap

Using the logins and credentials from sections 1 and 2, run:

```bash
bash scripts/bootstrap.sh apply
```

**Expected:** `Bootstrap complete`; credentials are in Key Vault and the protected
GitHub environments are configured. No AKS resources exist yet.
Continue with [Deploy AKS and the platform](../README.md#2-deploy-aks-and-the-platform).

This makes real Azure/GitHub changes **without a second confirmation**.
The [documented demo footprint](../README.md#boundaries-and-costs) is the default.

## Configuration (optional)

Skip this section for the default setup. **No config file, manual IP lookup or
cost-acknowledgement export is needed.** Bootstrap discovers unset values;
Terraform supplies static defaults.

| Terraform setting               | Default                         | What it controls                                                                                                 |
| ------------------------------- | ------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `subscription_id`               | Selected Azure CLI subscription | Deployment target; must match `az account show`                                                                  |
| `github_repository`             | Current checkout's `owner/repo` | Public repository trusted to deploy and register runners                                                         |
| `operator_api_cidrs`            | Detected public IPv4 plus `/32` | Inbound Key Vault/AKS API allowlist; list of public CIDRs, `/24` or narrower                                     |
| `prefix`                        | `arcdemo`                       | Resource names; 3-12 lowercase letters/digits, starting with a letter                                            |
| `location`                      | `westeurope`                    | Azure region; check VM/zone availability before changing                                                         |
| `environments`                  | `["demo"]`                      | Selectable disposable environments; each deployed environment adds its own VM footprint and is torn down nightly |
| `monthly_budget_amount`         | `100`                           | Monthly alert in billing-currency units, not a spending cap; `null` in a vars file disables it                   |
| `baseline_cost_acknowledgement` | `"2xD4s_v5+1-2xD4ds_v5"`        | Compatibility setting for the supported demo footprint; leave at its default                                     |

The public CIDR allows **inbound Key Vault/AKS API access**, not a LAN subnet.
Runner/job Pods and BuildKit already allow all outbound traffic.
For corporate/VPN/proxy routing, override `operator_api_cidrs` with the approved
**public** egress CIDR, not `192.168.x.x`, `10.x.x.x` or `0.0.0.0/0`.
MSDN/Visual Studio subscriptions support budgets; see [credit/spending-limit notes](prerequisites.md#visual-studio--msdn-credits).

### Environment variables

Prefix any Terraform setting above with `TF_VAR_`. Encode lists as JSON.
For example, before the first bootstrap:

```bash
export TF_VAR_prefix="customarc"
export TF_VAR_monthly_budget_amount=50
export TF_VAR_operator_api_cidrs='["YOUR_APPROVED_PUBLIC_IPV4/32"]'
bash scripts/bootstrap.sh apply
```

Replace the CIDR placeholder with your approved public range, or omit that export
to keep automatic discovery. Keep runner credentials in `ARC_DEMO_GH_*`,
**never** Terraform variables or vars files.

### Multiple environments

Before the first bootstrap, for example:

```bash
export TF_VAR_environments='["demo","staging"]'
bash scripts/bootstrap.sh apply
```

Select either environment in Deploy, Run demo or Teardown. Bootstrap configures
each environment's own identity, state/plan containers, vault and workload group;
deployment creates a separate AKS cluster and unique runner labels.
**All bootstrapped environments are disposable and included in nightly teardown.**
An unrelated environment created only in GitHub is not a deployment target.
To add an environment later, edit `environments` in the saved inputs and rerun
bootstrap with that file; file values override `TF_VAR_*`.

### Override file

Alternatively, copy [the example vars file](../infra/bootstrap/config.tfvars.example),
replace its placeholders, and pass it directly:

```bash
install -d -m 700 .local
cp infra/bootstrap/config.tfvars.example .local/custom.tfvars
# Edit .local/custom.tfvars before running:
bash scripts/bootstrap.sh apply .local/custom.tfvars
```

**Precedence:** explicit vars file > `TF_VAR_*` > defaults/discovery. HCL and JSON
vars files are both supported. Supplied repository/CIDR values skip discovery.
Native Terraform auto-loaded vars files also retain their normal precedence.
The selected Azure CLI subscription must match the resolved `subscription_id`.

Set target overrides before the first bootstrap; changing the prefix later is
rejected if it would replace resources. Bootstrap rejects resource deletion/
replacement and checks runner-registration access before apply.

## Reruns

Resolved nonsecret inputs are saved with owner-only permissions to
`.local/bootstrap-resolved.tfvars.json`. Your runner credentials remain in your
calling shell for retries; internally, bootstrap removes the runner PAT from
the environment before invoking Terraform.
Bootstrap rediscovers the repository's default OIDC subject format on each run
and updates the exact environment-scoped Entra trust in place. Custom OIDC
subject templates are not supported. If an Azure login fails with AADSTS700213
after a GitHub subject-format change, rerun bootstrap before retrying Deploy
or Teardown.

For retries/redeployment, repeat the PAT prompt if needed and reuse the saved inputs:

```bash
bash scripts/bootstrap.sh apply .local/bootstrap-resolved.tfvars.json
```

Keep the same target settings. Resolve permission/firewall/RBAC-propagation
failures; never delete state or backend files to start over.

### When your public IP changes

1. Sign in as in [section 1](#1-sign-in), select the original subscription,
   and supply the same ARC runner credentials as in
   [section 2](#2-supply-runner-credentials).
2. From the shell that needs access, run:

   ```bash
   bash scripts/bootstrap.sh refresh-ip
   ```

   This detects the public IPv4, replaces **all** operator CIDRs with its `/32`,
   and reruns bootstrap using the remaining saved inputs. Other operators'
   addresses lose access. It changes Azure/GitHub configuration, including Key
   Vault access, without another confirmation; it does not update existing AKS.
   The command requires the saved inputs and backend configuration. It first
   applies a guarded vault-firewall-only Terraform plan so the normal plan can
   read certificates. If a later step fails, the vault firewall may already
   have changed; investigate the error and retry without deleting state.

3. Run [Deploy](quickstart.md#2-deploy--manual-workflow) for each affected
   environment and wait for success. Deploy applies the updated AKS API
   allowlist and any other pending Terraform changes from `main`. Then retry
   `kubectl`. Do not widen the allowlist to `0.0.0.0/0`.

### Upgrading the environment layout

If you already applied the older three-environment bootstrap, consolidation
removes the old operation-specific environments/identities and changes a role
assignment. The bootstrap deletion/replacement guard intentionally rejects
that in-place update. Tear down workloads, then decommission bootstrap using
the old revision and its saved inputs before bootstrapping the new layout.
Do not delete state, leave old federated identities unmanaged, or bypass the guard.
This migration is unnecessary for a fresh bootstrap.

## What it creates

- Dedicated bootstrap resource group, empty workload groups and geo-redundant Blob state.
- The subscription's `EncryptionAtHost` feature is registered automatically before apply.
  Bootstrap leaves this shared, non-billable subscription capability registered on teardown.
  Rerun bootstrap after upgrading an older checkout before deploying host-encrypted node pools.
  Shared keys/public blobs are disabled; TLS, versioning and seven-day recovery
  are enabled. State starts locally and migrates to its own Azure backend.
- A separate RBAC Key Vault per workload, with purge protection and seven-day
  soft deletion. Its public data endpoint permits only operator CIDRs; AKS
  gets a private endpoint during deployment. The operator gets Secrets Officer.
  **No App key or other secret value is managed by Terraform.**
- One GitHub Environment and exact repository/environment OIDC trust per workload
  (`demo` by default). There are no Azure client secrets.
- `main` deployment restrictions, no manual approval gates,
  environment-scoped variables and unattended nightly teardown.
  The Terraform GitHub provider uses the operator's GitHub CLI token.
- A Key Vault-generated vault-reader certificate. Only its public certificate
  is registered in Entra and stored in Terraform; the private key stays in the
  vault. Deployment pins the matching secret version for ARC.
- The selected GitHub App credentials or PAT, uploaded directly by Azure CLI
  after state migration, never passed through Terraform.
- A private plan container with one-day lifecycle expiry. State recovery
  settings also retain deleted data for seven days; apply rejects plans older
  than 24 hours regardless of physical reclamation.
- A `lifecycle.lock` blob, used to coordinate complete cloud mutations.
- Operator-initialized empty workload state for the first preview.
  Terraform creates it; the script never generates state.
- A monthly budget alert covering workload, managed-node **and** state resource
  groups, including the VM charges. Alerts are not a spending cap.
- Registration of the Azure providers used by bootstrap and AKS/Flux deployment.
  Consumption registration is required only when the optional budget is enabled.
  Subscription-wide provider registrations are retained after cleanup.

Configuration—not secret values—is also exported to `.local/environments.json`
for inspection and recovery. No separate GitHub variable import is required.

Each configured environment (`demo` by default) has:

- Workload Contributor / AKS RBAC Cluster Admin.
- Its own state/plan-container writer and scoped vault/network/regional reads.
- `main`-only access, without a reviewer or wait timer.

Preview, deploy and teardown use this same lifecycle identity and appear in one
environment history. Preview does not apply changes, but is **not a read-only
permission boundary**. Demo/benchmark jobs have no Azure OIDC permission.
This no-approval design is intentional for the demo, not a production approval model.
Bootstrap publishes the repository-level `WORKLOAD_ENVIRONMENTS` list for target
validation and nightly cleanup. Do not edit it manually or shadow it in an environment.

The lifecycle identity can approve its vault's private endpoint and delegate only
**Key Vault Secrets User to service principals** at that vault. They cannot
grant Owner, administrator or secret-write roles through that delegation.
They can separately delegate only Network Contributor to service principals
within their workload group, for the AKS control-plane identity.
They cannot read bootstrap state. Treat their AKS access as cluster
administrator access; protect reviewed code and environment administration.

The state endpoint is public HTTPS for GitHub-hosted CI; data still requires
scoped Entra RBAC. Fully private state requires a private deployment runner and
is not silently provisioned.

## Runner authentication and rotation

The PAT is removed from the exported environment before Terraform starts;
only the GitHub preflight/import helpers receive it. Temporary HTTPS request
headers have owner-only permissions and are removed on exit.
The existing vault secret name `arc-github-app` is retained in both modes:
App mode stores the three `github_app_*` fields; PAT mode stores
`{"github_token":"..."}`. Both ARC scale sets read that same secret through
their existing vault configuration. No PAT is placed in GitHub variables,
Helm values, Terraform state or the local config.

To change authentication or renew a credential, tear down the AKS demo, rerun
bootstrap with the replacement credentials, then deploy again.
This ensures new controllers/listeners load the new credential rather than
assuming an immediate live reload. Revoke the old PAT/key in GitHub yourself;
writing a new vault version does not revoke it. Teardown does not require the
runner PAT or App PEM.

## Interrupted operations

State migration failure is not permission to initialize an empty backend.
Preserve `.local`, the ignored backend override and existing state copies.
Compare state lineage/serial, restore the intended backend configuration and
retry `terraform -chdir=infra/bootstrap init -migrate-state`. Remote storage
recovery and local snapshots are the recovery sources.

Cloud mutations acquire an infinite Azure blob lease and release it on normal
or trapped failure. A queued ARC job never holds the
lease. A hard runner loss can leave it held: **never break it automatically**.
First verify in GitHub and Azure that no deployment, teardown or
ARM operation is running. Then an authorized operator can explicitly recover:

```bash
ACCOUNT=$(jq -er '.demo.TF_STATE_ACCOUNT' .local/environments.json)
GROUP=$(jq -er '.demo.AZURE_RESOURCE_GROUP' .local/environments.json)
# If AKS still exists, inspect its API allowlist for a stranded CI /32:
az aks show --resource-group "$GROUP" --name "$GROUP-aks" \
  --query apiServerAccessProfile.authorizedIpRanges
# Replace with the actual approved operator CIDRs, never a broad temporary range:
APPROVED_CIDRS="YOUR_APPROVED_PUBLIC_IPV4/32"
az aks update --resource-group "$GROUP" --name "$GROUP-aks" \
  --api-server-authorized-ip-ranges "$APPROVED_CIDRS" --output none
az storage blob show --account-name "$ACCOUNT" --container-name demo \
  --name lifecycle.lock --auth-mode login --query properties.lease
# Only after the checks above:
az storage blob lease break --account-name "$ACCOUNT" --container-name demo \
  --blob-name lifecycle.lock --lease-break-period 0 --auth-mode login
```

This is a lifecycle lease, **not** Terraform's state lock. Do not use
`terraform force-unlock` to remove it. RBAC propagation failures must be
reported and retried after propagation, not bypassed with account keys.

## Bootstrap cleanup

Destroy the workload first, then use the exact original prefix:

```bash
config=.local/bootstrap-resolved.tfvars.json
bash scripts/bootstrap.sh destroy "$config" \
  "$(jq -er .subscription_id "$config")" "$(jq -er .prefix "$config")"
```

Cleanup refuses occupied workload/managed-node groups, held lifecycle leases, unexpected
containers and unmanaged bootstrap resources. It exports recovery state and
migrates locally before deleting its remote backend. The destroy plan is
applied without another prompt.

Bootstrap cleanup also deletes the imported vault secrets with their vault.
Purge protection retains the soft-deleted vault for seven days; the original
App PEM, when used, must remain safely stored outside this checkout.
Vault deletion does not revoke a PAT in GitHub. Local protected recovery
snapshots remain. Do not discard them after failure.

Offline tests do not prove Azure migration, RBAC propagation or recovery. A
real first run must check these outcomes explicitly before customer use.
