# Prerequisites: check each before deployment

Start with the [bootstrap recipe](bootstrap.md), then the
[workflow guide](quickstart.md). Do not send private
keys/tokens in chat, commit them, or put them in Terraform/GitHub variables.

## A. Local tools

Use the devcontainer, or Linux with Bash 4+, jq 1.7+, GNU coreutils, OpenSSL,
Azure CLI, GitHub CLI, Git, `curl` and **Terraform 1.17.2**:

```bash
for tool in bash git curl jq realpath sha256sum stat openssl az gh terraform; do
  command -v "$tool" || printf 'MISSING: %s\n' "$tool"
done
bash --version | head -n 1
terraform version
jq --version
az version --query '"azure-cli"' -o tsv
gh --version
```

**Ready:** no missing tools and the required versions match. The devcontainer
pins Terraform; if jq is missing, install it:

```bash
sudo -A apt-get update
sudo -A apt-get install -y jq
```

Use the official [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli),
[GitHub CLI](https://cli.github.com/) or
[Terraform](https://developer.hashicorp.com/terraform/install) installer for
other missing tools. Do not replace the version pin just to pass validation.
Pinned workflow setup actions install Azure Developer CLI, kubelogin and
kubectl matching the bootstrap-selected AKS version. No local Helm installation
or custom tool-installer script is needed for the four-stage flow.

[Contributor validation](../CONTRIBUTING.md) also requires ShellCheck, Node.js,
Docker, Helm and kubectl; the cache render test uses Docker and OpenSSL.
The lint container supplies its own pinned lint tools. Kind is needed only for
optional local cluster tests. None of these contributor-only tools are needed
for bootstrap or deployment. Production ARC never uses DinD.

## B. Azure authority and subscription

### Select and verify

```bash
az login
az account set --subscription "YOUR_SUBSCRIPTION_UUID"
az account show --query '{subscription:id,name:name,tenant:tenantId,state:state}' -o table
OPERATOR_OBJECT_ID=$(az ad signed-in-user show --query id -o tsv)
SUBSCRIPTION_ID=$(az account show --query id -o tsv)
az role assignment list --assignee "$OPERATOR_OBJECT_ID" \
  --include-groups --include-inherited --scope "/subscriptions/$SUBSCRIPTION_ID" \
  --query '[].{role:roleDefinitionName,scope:scope}' -o table
```

Skip login if already signed in. **Ready:** the intended subscription is
`Enabled` and you have active authority to:

- Create groups, storage, RBAC Key Vault and the filtered cost budget.
- Create the narrowly scoped custom roles and role assignments in bootstrap.
- Register required Azure resource providers.

Contributor plus **unrestricted RBAC administration** is a common arrangement;
existing Owner also suffices, but is **never granted to CI**. Contributor alone
cannot bootstrap role assignments. Conditional/PIM roles, deny assignments,
directory policy and Azure Policy can still prevent an operation.
Activate eligible PIM roles first. If unclear, use **Subscription → Access
control → View my access** and have an administrator confirm those capabilities.
An empty/denied CLI lookup is not permission granted.
Azure Owner is not Kubernetes data-plane access: operator `kubectl` debugging
needs a separately approved AKS RBAC role. Deployment CI receives its own role.

### Entra permission is separate

Subscription Owner does not imply app-registration rights. Check **Entra admin
center → Users → User settings → App registrations**. Your login must be allowed
to create apps/service principals, own them and manage their federated
credentials. If registration is disabled, an Entra administrator must provide
an approved app-registration role or assist.

`az ad app list` proves read access only. There is no universal read-only test
that proves all these write operations. Bootstrap explicitly makes the operator
an owner of its new apps/service principals for later maintenance.

### Network, capacity and cost

- [Bootstrap](bootstrap.md#3-run-bootstrap) detects your
  **public internet egress IPv4** through `api.ipify.org` and uses `/32` when
  `operator_api_cidrs` is unset. For corporate/VPN/proxy routing, set native
  `TF_VAR_operator_api_cidrs='["YOUR_APPROVED_PUBLIC_IPV4/32"]'` or use a vars file
  (`/24` or narrower). Do not use a private LAN range.
  This protects inbound vault/AKS API access, not workload egress.
  Demo runner/job Pods and BuildKit already permit all outbound traffic.
- During automation, only the running hosted CI machine's `/32` is temporarily
  added. Entra RBAC still applies, and the original list is restored. A hard
  runner loss needs [explicit recovery](bootstrap.md#interrupted-operations).
- Verify outbound HTTPS/DNS to Azure, GitHub/GHCR, public chart/image endpoints
  and their legitimate blob redirects. No private upstream credentials are
  shared through the cache.

```bash
az aks get-versions --location westeurope -o table
az vm list-usage --location westeurope -o table
az vm list-skus --location westeurope --resource-type virtualMachines --all \
  --query "[?name=='Standard_D4ds_v5' || name=='Standard_D4s_v5'].{name:name,restrictions:restrictions}" -o json
```

**Ready:** a stable supported AKS patch, both VM SKUs available in **zone 2**,
and sufficient regional, DSv5 (8) and DDSv5 (8) quota. The full footprint can reach
**20 regional vCPUs** including one upgrade surge VM. These checks do not guarantee live capacity.
The baseline is two D4 system VMs plus one D4ds runner VM, not one cheap VM.
Runner VMs need the local temp disk for their ephemeral OS disk, where
containerd unpacks image layers.
Confirm current Azure prices before deploying. Bootstrap defaults to this
bounded profile and configures the matching workflow variable automatically;
no separate acknowledgement export is needed.

The optional monthly budget is an alert, not a cap; it includes the managed-node
resource group where AKS VM charges actually land. Some subscription offers
restrict Cost Management: explicitly set bootstrap
`monthly_budget_amount = null` only if unsupported and monitor spend manually.

### Visual Studio / MSDN credits

Microsoft explicitly documents [budget support for MSDN and Visual Studio subscriptions](https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/tutorial-acm-create-budgets#create-a-budget-in-the-azure-portal).
Check **Subscriptions → your subscription → Cost Management → Budgets**.
The demo budget uses calendar months, which can differ from your credit renewal
date. Alerts do not stop resources and may be delayed.
Keep the separate [Visual Studio credit spending limit](https://azure.microsoft.com/en-us/pricing/member-offers/credit-for-visual-studio-subscribers/)
enabled if you want services stopped when the included credit is exhausted.
Do not remove that limit just to run this demo.

## C. GitHub authentication and environments

### Repository administration

```bash
gh auth login --hostname github.com
gh auth status
ARC_DEMO_GH_REPOSITORY=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
gh repo view "$ARC_DEMO_GH_REPOSITORY" --json nameWithOwner,viewerPermission
```

**Ready:** `ADMIN`, or assistance from the repository administrator. `WRITE`
can dispatch but cannot configure every environment/protection. Authorize the
CLI for organization SSO when required.

The demo repository must be **public**: Flux reads `main`
anonymously. Bootstrap rejects private repositories rather than placing a Git
token in Terraform state. Private Git source authentication is not configured.

### PAT setup (fastest start)

Use your GitHub **Settings → Developer settings → Personal access tokens**.
Choose either:

- **Fine-grained token** (preferred PAT option): select the target resource
  owner, **Only select repositories**, and this demo repository. Grant repository
  **Administration: Read and write**; Metadata read access is automatic.
  Leave other permissions unset.
- **Classic token**: grant **`repo`**, as required by ARC even for repository
  runners on a public repository. This is broader than a fine-grained PAT.
  Organization-runner `admin:org` permission is not needed here.

The token owner must administer the repository. Set the shortest practical
expiry, obtain organization approval/SSO authorization if required, and check
the owner's PAT policies. Enter the token only in the
[bootstrap guide's hidden prompt](bootstrap.md#pat-quickest-start).
No App ID, installation ID or PEM is required.

The runner credential (`ARC_DEMO_GH_PAT`) is **not** the operator's `GH_TOKEN` /
`GITHUB_TOKEN` or the short-lived workflow token. Keep `gh auth login` as the
separate operator login used to configure environments. Bootstrap never copies
that token into the runner credential or falls back between PAT and App.
App settings take precedence over PAT and must be complete.
Both modes must pass the real runner-registration API check before apply.

See GitHub's [ARC authentication requirements](https://docs.github.com/en/actions/how-tos/manage-runners/use-actions-runner-controller/authenticate-to-the-api).
Apps are preferred for longer-lived deployments; a PAT is user-bound and
requires renewal/revocation. Neither mode changes Azure OIDC authentication.

### App setup and a real permission check

Create a dedicated **GitHub App for ARC runner registration**, not an OAuth App
or an Entra application. The App identifies ARC to GitHub; its installation
limits which repository ARC can manage runners for.

1. In the intended owner account/organization's **Settings → Developer settings
   → GitHub Apps**, register an App. Use a descriptive name and homepage
   `https://github.com/actions/actions-runner-controller`; disable the webhook.
2. Grant repository **Administration: Read and write** and **Metadata:
   Read-only**. This demo registers at repository scope, not enterprise scope.
   Organization-wide runner permission is not a substitute for repository
   Administration. Metadata read access is selected automatically by GitHub.
   Leave other permissions at **No access**; no Contents, Workflows or
   organization-level runner permission is needed for this repository-scoped setup.
3. Generate a private key, save the PEM outside the checkout, `chmod 600`.
   Record the numeric **App ID** shown on the App's settings page, not Client ID.
4. Install it on the target owner; choose **Only select repositories** and the
   demo repository. Record the numeric installation ID from its installation
   URL; confirm it is not suspended and permissions are approved.
   Open **Settings → Applications → Installed GitHub Apps → Configure** for a
   personal account, or the organization's installed GitHub Apps settings.
   The last number in the URL is `ARC_DEMO_GH_APP_INSTALLATION_ID`, for example:

   ```text
   https://github.com/settings/installations/12345678
                                             ^ installation ID, not App ID
   ```

   One App can have multiple installations; use the ID for the owner of this
   demo repository.

5. Bootstrap runs the real permission check automatically before applying
   resources. To troubleshoot the App independently, run:

   ```bash
   bash scripts/bootstrap/check-github-auth.sh app "$ARC_DEMO_GH_REPOSITORY" \
     "$ARC_DEMO_GH_APP_ID" "$ARC_DEMO_GH_APP_INSTALLATION_ID" "$ARC_DEMO_GH_APP_KEY_FILE"
   ```

**Ready:** bootstrap's check reports `PASS` without printing credentials. It verifies
App authentication and the repository runner-registration endpoint, creating a
short-lived token but **no runner**. A personal owner is not rejected merely
because GitHub's ARC guide illustrates an organization; the actual API check
is mandatory. A later listener/runner registration still proves full ARC
compatibility. PAT is used only when no App settings are supplied, not as a fallback.

The Azure OIDC app is a **different identity**, created by bootstrap. It needs
no App PEM or Azure client secret.

Both authentication modes use the existing native ARC Key Vault integration.
GitHub currently labels that integration **public preview**; PAT authentication
itself is supported. Review this limitation before treating the demo as a
production reference.

### One environment, main only

Bootstrap creates one GitHub Environment per configured name (`demo` by default)
using Terraform and sets its
nonsecret variables. Preview, deploy, demo and teardown jobs all use it, so their
history appears together. It accepts only branch `main`, not unrestricted
branches/tags, and has **no required reviewers or wait timer**.
No separate environment creation or variable import is needed.

Protect `main` and restrict who can change environments/workflows. Lifecycle jobs
share one Azure identity, including preview; that identity has mutation access.
Workload/benchmark jobs still receive no Azure OIDC permission.
Choose a bootstrap-managed environment. The GitHub picker also lists unrelated
environments, but those do not have this demo's Azure configuration or ARC runners.
For verification after bootstrap:

```bash
gh api "repos/$ARC_DEMO_GH_REPOSITORY/environments/demo" \
  --jq '{name,protection_rules,deployment_branch_policy}'
gh api "repos/$ARC_DEMO_GH_REPOSITORY/environments/demo/deployment-branch-policies" \
  --jq '.branch_policies[] | {name,type}'
```

**Ready:** the saved UI/API configuration matches those restrictions.
A successful response alone is not protection; 404 may mean a missing
environment or insufficient access. Plan/repository visibility affects feature
availability: unavailable safeguards need an explicitly reviewed alternative
before customer use, not a silent bypass.

Bootstrap also enables repository `SCHEDULED_TEARDOWN_ENABLED`. Do not shadow
it with an environment variable. Keep `demo` free of approval gates so nightly
cleanup remains unattended; the same applies to every additional bootstrapped
environment. Nightly teardown covers all of them.
