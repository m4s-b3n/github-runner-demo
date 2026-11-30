#!/usr/bin/env bash
# GitHub-hosted CI entry point for the complete disposable demo.
# Usage: environment.sh targets|plan|deploy|teardown.
# Dependencies: Bash, Terraform 1.17.2, jq, Azure CLI already logged in with OIDC.
# Configuration comes only from the selected GitHub environment, never CLI code.
# Uses environment.tfstate in the selected environment container, not bootstrap.tfstate.
# All operations share the environment identity. Plan emits a saved plan;
# deploy checks its checksum/commit/target and applies without approval.
# An Azure blob lease spans Terraform AND Kubernetes changes. Queued demo jobs
# never hold it, so they cannot strand nightly cleanup.
# Teardown deletes tracked workload resources, not the bootstrap group/storage,
# identities or the existing empty workload group. Nonzero failures propagate.
set -euo pipefail
umask 077

usage() {
	cat <<'HELP'
Usage: bash .github/scripts/environment.sh targets|plan|deploy|teardown

CI-only entry point: trusted main branch, bootstrapped workload, environment-scoped OIDC.
All actions require WORKLOAD_ENVIRONMENTS (bootstrap-managed JSON name array).
targets emits the selected environment, or every environment for scheduled cleanup;
it requires no Azure login. Other actions require SELECTED_ENVIRONMENT,
AZURE_CLIENT_ID, AZURE_TENANT_ID, AZURE_SUBSCRIPTION_ID, AZURE_RESOURCE_GROUP, TF_STATE_GROUP,
TF_STATE_ACCOUNT, TF_STATE_CONTAINER matching SELECTED_ENVIRONMENT. Plan also needs
AKS_KUBERNETES_VERSION and OPERATOR_API_CIDRS (JSON IPv4 CIDR array).
Plan/deploy use PLAN_FILE in RUNNER_TEMP; deploy requires its matching .json
metadata from this workflow run. Terraform configures Flux at the reviewed commit.
Manual teardown requires CONFIRM_RESOURCE_GROUP to equal AZURE_RESOURCE_GROUP;
scheduled teardown requires SCHEDULED_TEARDOWN_ENABLED=true.

Creates real billable AKS resources and installs ARC/cache. Backend/state and
bootstrap-owned resources survive teardown. See docs/quickstart.md.
HELP
}
if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
	usage
	exit 0
fi
fail() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}
[[ $# == 1 ]] || fail 'Select targets, plan, deploy or teardown'
action=$1
[[ "$action" =~ ^(targets|plan|deploy|teardown)$ ]] || fail 'Unknown lifecycle action'
[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/main ]] ||
	fail 'Lifecycle commands run only in GitHub Actions on main'
jq -e 'type=="array" and length>0 and length<=256 and length==(unique|length) and
  all(.[]; type=="string" and test("^[a-z][a-z0-9-]{1,18}[a-z0-9]$") and
    (contains("--")|not) and .!="bootstrap" and (endswith("-plans")|not))' \
	<<<"${WORKLOAD_ENVIRONMENTS:-null}" >/dev/null ||
	fail 'Rerun bootstrap to configure WORKLOAD_ENVIRONMENTS as a nonempty array of valid, unique environment names (maximum 256)'
if [[ "$action" == targets && "${GITHUB_EVENT_NAME:-}" == schedule ]]; then
	printf 'environments=%s\n' "$(jq -c . <<<"$WORKLOAD_ENVIRONMENTS")"
	exit 0
fi
jq -e --arg selected "${SELECTED_ENVIRONMENT:-}" 'index($selected)!=null' \
	<<<"$WORKLOAD_ENVIRONMENTS" >/dev/null || fail 'Select an environment managed by this bootstrap'
if [[ "$action" == targets ]]; then
	printf 'environments=%s\n' "$(jq -cn --arg selected "$SELECTED_ENVIRONMENT" '[$selected]')"
	exit 0
fi
for variable in AZURE_CLIENT_ID AZURE_TENANT_ID AZURE_SUBSCRIPTION_ID AZURE_RESOURCE_GROUP TF_STATE_ACCOUNT TF_STATE_CONTAINER RUNNER_TEMP; do
	[[ -v "$variable" && -n "$(printenv "$variable")" ]] || fail "Missing GitHub environment variable $variable"
done
[[ "$TF_STATE_CONTAINER" == "$SELECTED_ENVIRONMENT" ]] ||
	fail 'State container must match the selected environment'
if [[ "$action" != teardown ]]; then
	[[ "${TF_PLAN_CONTAINER:-}" == "$SELECTED_ENVIRONMENT-plans" ]] ||
		fail 'Plan container must match the selected environment'
fi
for variable in AZURE_KEY_VAULT_NAME TF_STATE_GROUP; do
	[[ -v "$variable" && -n "$(printenv "$variable")" ]] ||
		fail "Missing GitHub environment variable $variable"
done
[[ "$AZURE_RESOURCE_GROUP" != "$TF_STATE_GROUP" ]] || fail 'Workload group must not be the state group'
[[ "$AZURE_RESOURCE_GROUP" =~ ^[a-z][a-z0-9-]{2,62}$ ]] || fail 'Invalid workload resource group'

if [[ "$action" == teardown ]]; then
	if [[ "${GITHUB_EVENT_NAME:-}" == schedule ]]; then
		[[ "${SCHEDULED_TEARDOWN_ENABLED:-}" == true ]] || fail 'Nightly teardown has not been explicitly enabled'
	else
		[[ "${CONFIRM_RESOURCE_GROUP:-}" == "$AZURE_RESOURCE_GROUP" ]] ||
			fail 'Manual teardown requires the exact workload resource-group name'
	fi
fi

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
# Azure/platform lifecycle mutations share one lease; the in-cluster benchmark
# uses its own lock and can be interrupted by deliberate/nightly teardown.
# shellcheck source=.github/scripts/azure.sh
source "$root/.github/scripts/azure.sh"
cleanup() {
	local status=$?
	trap - EXIT
	if ! lifecycle_release; then
		printf 'ERROR: failed to release lifecycle lease; operator recovery is required.\n' >&2
		status=1
	fi
	exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
tf_root="$root/infra/environment"
tf() { terraform "-chdir=$tf_root" "$@"; }
export ARM_USE_OIDC=true ARM_USE_AZUREAD=true
export ARM_CLIENT_ID="$AZURE_CLIENT_ID" ARM_TENANT_ID="$AZURE_TENANT_ID"
export ARM_SUBSCRIPTION_ID="$AZURE_SUBSCRIPTION_ID"
export TF_IN_AUTOMATION=true TF_INPUT=false
export TF_VAR_subscription_id="$AZURE_SUBSCRIPTION_ID"
export TF_VAR_resource_group_name="$AZURE_RESOURCE_GROUP"
export TF_VAR_environment="$SELECTED_ENVIRONMENT"
export TF_VAR_key_vault_name="$AZURE_KEY_VAULT_NAME"
export TF_VAR_key_vault_resource_group="$TF_STATE_GROUP"

if [[ "$action" == plan ]]; then
	[[ -n "${AKS_KUBERNETES_VERSION:-}" && -n "${OPERATOR_API_CIDRS:-}" ]] ||
		fail 'Configure AKS_KUBERNETES_VERSION and OPERATOR_API_CIDRS first'
	export TF_VAR_kubernetes_version="$AKS_KUBERNETES_VERSION"
	export TF_VAR_operator_api_cidrs="$OPERATOR_API_CIDRS"
	: "${ARC_VAULT_CLIENT_ID:?Missing bootstrap vault-reader client ID}"
	: "${ARC_VAULT_CERT_VERSION:?Missing bootstrap certificate version}"
	export TF_VAR_github_repository="$GITHUB_REPOSITORY"
	export TF_VAR_git_commit="$GITHUB_SHA"
	export TF_VAR_arc_vault_client_id="$ARC_VAULT_CLIENT_ID"
	export TF_VAR_arc_vault_cert_version="$ARC_VAULT_CERT_VERSION"
fi
# Teardown intentionally leaves deploy-only inputs null. Destroy operates from
# recorded state and must work after a patch version stops being offered.
tf init -input=false -lockfile=readonly \
	"-backend-config=resource_group_name=$TF_STATE_GROUP" \
	"-backend-config=storage_account_name=$TF_STATE_ACCOUNT" \
	"-backend-config=container_name=$TF_STATE_CONTAINER" \
	"-backend-config=key=environment.tfstate" \
	"-backend-config=use_oidc=true" "-backend-config=use_azuread_auth=true"
tf validate

if [[ "$action" == plan ]]; then
	jq -e 'type=="array" and length>0 and all(.[]; type=="string")' \
		<<<"$OPERATOR_API_CIDRS" >/dev/null || fail 'OPERATOR_API_CIDRS must be a nonempty JSON string array'
	location=$(az group show --name "$AZURE_RESOURCE_GROUP" --query location -o tsv)
	versions=$(az aks get-versions --location "$location" -o json)
	jq -e --arg version "$AKS_KUBERNETES_VERSION" \
		'any(.values[]; .isPreview!=true and (.patchVersions | has($version)))' \
		<<<"$versions" >/dev/null || fail 'AKS patch version is not offered as a stable release in this region'
fi

plan="${PLAN_FILE:-$RUNNER_TEMP/arc-environment.tfplan}"
[[ "$plan" == "$RUNNER_TEMP/"* && "$plan" != *'/../'* ]] || fail 'PLAN_FILE must stay inside RUNNER_TEMP'
if [[ "$action" == plan ]]; then
	# Planning holds no mutation lease. Terraform rejects the saved plan if
	# another operation changes state before apply.
	tf plan -input=false -lock=false "-out=$plan"
	checksum=$(sha256sum -- "$plan")
	jq -n --arg sha "${checksum%% *}" --arg commit "$GITHUB_SHA" \
		--arg run "$GITHUB_RUN_ID" --arg subscription "$AZURE_SUBSCRIPTION_ID" \
		--arg environment "$SELECTED_ENVIRONMENT" --arg account "$TF_STATE_ACCOUNT" \
		--arg container "$TF_STATE_CONTAINER" \
		--arg group "$AZURE_RESOURCE_GROUP" --argjson created "$(date +%s)" \
		'{sha256:$sha,commit:$commit,run:$run,subscription:$subscription,
      environment:$environment,state_account:$account,state_container:$container,
      resource_group:$group,created_at:$created}' >"$plan.json"
	tf show -no-color "$plan" >"$RUNNER_TEMP/terraform-plan.txt"
	printf '%s\n' 'Plan only; no Azure resources changed.'
else
	lifecycle_acquire
	if [[ "$action" == deploy ]]; then
		[[ -f "$plan" && -f "$plan.json" ]] || fail 'Download the saved plan and metadata first'
		checksum=$(sha256sum -- "$plan")
		jq -e --arg sha "${checksum%% *}" --arg commit "$GITHUB_SHA" \
			--arg run "$GITHUB_RUN_ID" --arg subscription "$AZURE_SUBSCRIPTION_ID" \
			--arg environment "$SELECTED_ENVIRONMENT" --arg account "$TF_STATE_ACCOUNT" \
			--arg container "$TF_STATE_CONTAINER" \
			--arg group "$AZURE_RESOURCE_GROUP" --argjson now "$(date +%s)" \
			'.sha256==$sha and .commit==$commit and .run==$run and
       .environment==$environment and .state_account==$account and .state_container==$container and
       .subscription==$subscription and .resource_group==$group and
       (.created_at|type)=="number" and .created_at<=$now and $now-.created_at<=86400' "$plan.json" >/dev/null ||
			fail 'Plan checksum, commit, workflow run or deployment target does not match'
		tf apply -input=false -lock-timeout=5m "$plan"
		bash "$root/.github/scripts/platform.sh" deploy
		tf output
	else
		# Platform cleanup removes mirror overrides and finalizers while the API and
		# controller still exist, before their Azure resources are destroyed.
		platform_status=0
		bash "$root/.github/scripts/platform.sh" teardown || platform_status=$?
		if ((platform_status != 0)); then
			printf 'WARNING: Kubernetes cleanup failed; proceeding with destruction of tracked Azure resources to stop billing. Inspect runner registrations and remaining disks afterward.\n' >&2
		fi
		tf plan -destroy -input=false -lock-timeout=5m "-out=$plan"
		tf apply -input=false -lock-timeout=5m "$plan"
		((platform_status == 0)) || fail 'Azure destruction completed, but platform cleanup failed; review the explicit warning and cloud inventory'
	fi
fi
