#!/usr/bin/env bash
# Operator-only Azure bootstrap. Creates real storage, groups and Entra identities.
# State starts locally because its remote backend does not exist until apply.
# Dependencies: Bash 4+, jq, GNU realpath, curl, Azure/GitHub CLI login and Terraform.
# ARC credentials are read only by auth helpers, never passed to Terraform.
# Generated state/recovery files stay in .local/ or the backend override.
# Any command/precondition failure exits nonzero. A failed migration must be
# recovered using the existing states, never by initializing an empty backend.
set +x
set -euo pipefail
umask 077

usage() {
	cat <<'HELP'
Usage:
  bash scripts/bootstrap.sh apply [CONFIG [SUBSCRIPTION]]
  bash scripts/bootstrap.sh refresh-ip
  bash scripts/bootstrap.sh destroy CONFIG SUBSCRIPTION CONFIRM_PREFIX

CONFIG is an optional .tfvars or .tfvars.json override file for apply.
Native precedence: explicit file > TF_VAR_* > Terraform defaults/discovery.
Unset subscription/repository/operator CIDRs come from the selected Azure CLI
subscription, current GitHub checkout and public egress IPv4 /32.
The documented bounded demo footprint is the default; review its costs.
Resolved nonsecret inputs are saved to .local/bootstrap-resolved.tfvars.json.
SUBSCRIPTION, if supplied, must match the Azure CLI selection and resolved inputs.
Destroy requires CONFIG, SUBSCRIPTION and the exact state CONFIRM_PREFIX.

apply: create state/OIDC/vault resources and GitHub environments/variables,
       migrate state to Azure Blob Storage, import the selected GitHub credentials.
       App: ARC_DEMO_GH_APP_ID, ARC_DEMO_GH_APP_INSTALLATION_ID,
            ARC_DEMO_GH_APP_KEY_FILE (PEM outside Git).
       Otherwise: ARC_DEMO_GH_PAT (fine-grained Administration write, or classic repo).
       Any nonempty App setting selects App authentication and requires all three values.
       App takes precedence over PAT; authentication failure never falls back.
       The PAT is separate from the operator's gh login and never passed to Terraform.
refresh-ip: rerun apply using saved inputs, replacing all operator CIDRs with
       this shell's detected public IPv4 /32. Requires the same ARC credentials.
       Updates bootstrap resources; deploy each existing AKS environment separately.
destroy: require empty workload groups and no unmanaged bootstrap resources or
         unexpected containers; export state, migrate locally, then destroy.

These are real cloud operations. Requires operator role-assignment and Entra
app-registration authority, plus GitHub repository administration access.
No AKS deployment is done. Bootstrap enables unattended nightly teardown.
Failure leaves protected state/recovery files; do not delete them.
See docs/bootstrap.md for prerequisites and migration recovery.
HELP
}
if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
	usage
	exit 0
fi

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
tf_root="$root/infra/bootstrap"
local_dir="$root/.local"
override="$tf_root/backend_override.tf.json"
state="$local_dir/bootstrap.tfstate"

fail() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}
tf() { terraform "-chdir=$tf_root" "$@"; }
# The override switches backend types without editing committed Terraform.
local_backend() {
	jq -n --arg path "$state" '{terraform:{backend:{local:{path:$path}}}}' >"$override"
}
tf_input() {
	local value
	value=$(tf console -no-color "${var_args[@]}" <<<"jsonencode(var.$1)") || return
	# Unset required inputs are unknown in console; invalid inputs must still fail.
	if [[ "$value" == '(known after apply)' ]]; then
		printf 'null\n'
	else
		jq -er 'fromjson' <<<"$value"
	fi
}
set_operator_ip_override() {
	local cidrs
	cidrs=$(jq -cn --arg cidr "$1/32" '[$cidr]')
	var_args+=("-var=operator_api_cidrs=$cidrs")
}
validate_vault_refresh_plan() {
	jq -e --argjson cidrs "$2" '
    [.resource_changes[]? | select(.mode == "managed" and
      .type == "azurerm_key_vault" and .name == "github")] as $vaults |
    ($vaults | length > 0) and
    ($vaults | map(.index) | sort) == (.variables.environments.value | sort) and
    all(.resource_changes[]? | select(.mode == "managed");
      if .type == "azurerm_key_vault" and .name == "github" then
        (.change.actions == ["no-op"] or .change.actions == ["update"]) and
        (.change.after_unknown == {}) and
        (.change.after.name | type == "string" and length > 0) and
        (.change.before.network_acls | length == 1) and
        (.change.after.network_acls | length == 1) and
        ((.change.after.network_acls[0].ip_rules | sort) == ($cidrs | sort)) and
        ((.change.before | del(.network_acls[].ip_rules)) ==
          (.change.after | del(.network_acls[].ip_rules)))
      else .change.actions == ["no-op"] end)
  ' "$1" >/dev/null
}
verify_github_auth() {
	local repository=$1
	[[ $(gh repo view "$repository" --json viewerPermission --jq '.viewerPermission') == ADMIN ]] ||
		fail 'Bootstrap requires GitHub repository administration access'
	[[ $(gh repo view "$repository" --json visibility --jq '.visibility') == PUBLIC ]] ||
		fail 'Flux uses an anonymous public Git source; private repository authentication is not configured'
	if [[ "$auth_mode" == pat ]]; then
		ARC_DEMO_GH_PAT="$runner_pat" bash "$root/scripts/bootstrap/check-github-auth.sh" pat "$repository"
	else
		bash "$root/scripts/bootstrap/check-github-auth.sh" app "$repository" \
			"$ARC_DEMO_GH_APP_ID" "$ARC_DEMO_GH_APP_INSTALLATION_ID" "$ARC_DEMO_GH_APP_KEY_FILE"
	fi
}
github_oidc_prefix() {
	local repository=$1 settings=$2 details=$3
	jq -er --arg repository "$repository" --argjson details "$details" '
		select(.use_default == true and (.use_immutable_subject | type == "boolean")) |
		select(($details.full_name | ascii_downcase) == ($repository | ascii_downcase)) |
		select(($details.full_name | type) == "string" and
			($details.owner.login | type) == "string" and
			($details.name | type) == "string" and
			($details.id | type) == "number" and
			($details.owner.id | type) == "number") |
		if .use_immutable_subject then
			"repo:\($details.owner.login)@\($details.owner.id)/\($details.name)@\($details.id)"
		else
			"repo:\($details.full_name)"
		end
	' <<<"$settings"
}
ensure_host_encryption() {
	local feature_state attempt
	feature_state=$(az feature show --namespace Microsoft.Compute --name EncryptionAtHost \
		--query properties.state --output tsv)
	[[ "$feature_state" != Registered ]] || return 0
	[[ "$feature_state" == NotRegistered || "$feature_state" == Registering ]] ||
		fail "EncryptionAtHost requires operator attention: $feature_state"
	printf '%s\n' 'Enabling the subscription EncryptionAtHost prerequisite for encrypted AKS nodes.'
	az provider register --namespace Microsoft.Compute --wait --output none
	az feature register --namespace Microsoft.Compute --name EncryptionAtHost --output none
	for ((attempt = 0; attempt < 180; attempt++)); do
		feature_state=$(az feature show --namespace Microsoft.Compute --name EncryptionAtHost \
			--query properties.state --output tsv)
		case "$feature_state" in
		Registered)
			# Compute must refresh its feature registrations before creating VMs.
			az provider register --namespace Microsoft.Compute --wait --output none
			return 0
			;;
		NotRegistered | Registering) sleep 10 ;;
		*) fail "EncryptionAtHost registration requires operator attention: $feature_state" ;;
		esac
	done
	fail 'EncryptionAtHost registration timed out; inspect the subscription feature before retrying.'
}
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

[[ $# -ge 1 ]] || fail 'Choose apply, refresh-ip or destroy; see --help'
action=$1
refresh_operator_ip=false
case "$action" in
apply) [[ $# -le 3 ]] || fail 'Usage: bash scripts/bootstrap.sh apply [CONFIG [SUBSCRIPTION]]' ;;
refresh-ip)
	[[ $# == 1 ]] || fail 'Usage: bash scripts/bootstrap.sh refresh-ip'
	[[ -f "$local_dir/bootstrap-resolved.tfvars.json" && -f "$override" ]] ||
		fail 'Missing saved bootstrap inputs or backend configuration; preserve state and investigate'
	refresh_operator_ip=true
	action=apply
	;;
destroy) [[ $# == 4 ]] || fail 'Usage: bash scripts/bootstrap.sh destroy CONFIG SUBSCRIPTION CONFIRM_PREFIX' ;;
*) fail 'Choose apply, refresh-ip or destroy' ;;
esac
var_args=()
if [[ "$refresh_operator_ip" == true ]]; then
	config=$(realpath -e -- "$local_dir/bootstrap-resolved.tfvars.json")
	var_args+=("-var-file=$config")
elif [[ -n "${2:-}" ]]; then
	config=$(realpath -e -- "$2")
	var_args+=("-var-file=$config")
fi
expected_subscription=${3:-}
confirmation=${4:-}
[[ -z "$expected_subscription" || "$expected_subscription" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] ||
	fail 'SUBSCRIPTION must be a UUID'
auth_mode=""
runner_pat=""
export -n runner_pat
if [[ "$action" == apply ]]; then
	if [[ -n "${ARC_DEMO_GH_APP_ID:-}${ARC_DEMO_GH_APP_INSTALLATION_ID:-}${ARC_DEMO_GH_APP_KEY_FILE:-}" ]]; then
		auth_mode=app
		: "${ARC_DEMO_GH_APP_ID:?Set the numeric GitHub App ID}"
		: "${ARC_DEMO_GH_APP_INSTALLATION_ID:?Set the numeric GitHub App installation ID}"
		: "${ARC_DEMO_GH_APP_KEY_FILE:?Set the path to the downloaded App PEM outside the checkout}"
	else
		auth_mode=pat
		[[ "${ARC_DEMO_GH_PAT:-}" =~ ^[A-Za-z0-9_]+$ ]] ||
			fail 'Set ARC_DEMO_GH_PAT to a nonempty PAT without whitespace, or supply all GitHub App settings'
		runner_pat=$ARC_DEMO_GH_PAT
	fi
fi
unset ARC_DEMO_GH_PAT
for tool in az gh terraform jq realpath; do command -v "$tool" >/dev/null || fail "Missing $tool"; done
GITHUB_TOKEN=${GH_TOKEN:-${GITHUB_TOKEN:-$(gh auth token --hostname github.com)}}
[[ -n "$GITHUB_TOKEN" ]] || fail 'Authenticate the operator with gh auth login first'
export GITHUB_TOKEN
export GH_TOKEN="$GITHUB_TOKEN"
for variable in ARM_CLIENT_ID ARM_CLIENT_SECRET ARM_CLIENT_CERTIFICATE_PATH ARM_USE_OIDC \
	ARM_OIDC_TOKEN ARM_OIDC_TOKEN_FILE_PATH; do
	[[ ! -v "$variable" ]] || fail "Unset $variable; bootstrap requires operator Azure CLI auth"
done
mkdir -p -- "$local_dir"
chmod 700 -- "$local_dir"
account=$(az account show -o json)
default_subscription=$(jq -er .id <<<"$account")
[[ -z "$expected_subscription" || "${default_subscription,,}" == "${expected_subscription,,}" ]] ||
	fail 'Select the explicit subscription with az account set first'
[[ -v TF_VAR_subscription_id ]] || TF_VAR_subscription_id=$default_subscription
export TF_VAR_subscription_id
export ARM_SUBSCRIPTION_ID="$default_subscription"
ARM_TENANT_ID=$(jq -er .tenantId <<<"$account")
export ARM_TENANT_ID

if [[ ! -f "$override" ]]; then
	[[ "$action" == apply ]] || fail 'Missing backend configuration; refusing cleanup'
	local_backend
fi
tf init -input=false -lockfile=readonly
subscription=$(tf_input subscription_id)
[[ "${subscription,,}" == "${default_subscription,,}" ]] ||
	fail 'The resolved subscription_id must match az account show; select it with az account set first'

repository=$(tf_input github_repository)
if [[ "$repository" == null && "$action" == apply ]]; then
	TF_VAR_github_repository=$(cd "$root" && gh repo view --json nameWithOwner --jq .nameWithOwner)
	export TF_VAR_github_repository
	repository=$TF_VAR_github_repository
fi
[[ "$repository" != null ]] || fail 'Set github_repository to the repository used for bootstrap'
if [[ "$action" == apply ]]; then
	oidc_settings=$(gh api "repos/$repository/actions/oidc/customization/sub")
	repository_details=$(gh api "repos/$repository")
	oidc_prefix=$(github_oidc_prefix "$repository" "$oidc_settings" "$repository_details") ||
		fail 'Cannot determine the default GitHub OIDC subject; custom subject templates are not supported'
	# Always rediscover this value, even when a saved vars file contains an older prefix.
	var_args+=("-var=github_oidc_subject_prefix=$oidc_prefix")
	if [[ "$refresh_operator_ip" == true ]]; then
		command -v curl >/dev/null || fail 'Missing curl for public operator IP discovery'
		operator_ip=$(curl -4fsS --proto '=https' --max-time 20 https://api.ipify.org)
		set_operator_ip_override "$operator_ip"
	fi
	operator_cidrs=$(tf_input operator_api_cidrs)
	if [[ "$operator_cidrs" == null ]]; then
		command -v curl >/dev/null || fail 'Missing curl for public operator IP discovery'
		operator_ip=$(curl -4fsS --proto '=https' --max-time 20 https://api.ipify.org)
		TF_VAR_operator_api_cidrs=$(jq -cn --arg cidr "$operator_ip/32" '[$cidr]')
		export TF_VAR_operator_api_cidrs
		operator_cidrs=$TF_VAR_operator_api_cidrs
	fi
	printf 'Bootstrap subscription: %s\nPublic API allowlist: %s\n' "$subscription" "$operator_cidrs"
	verify_github_auth "$repository"
	if [[ "$refresh_operator_ip" == true ]]; then
		# Certificate refresh needs data-plane access, so update only the vault ACL
		# before the full plan. Refuse any unrelated or unknown targeted changes.
		tf plan -input=false "${var_args[@]}" -target=azurerm_key_vault.github \
			"-out=$local_dir/vault-ip-refresh.tfplan"
		tf show -json "$local_dir/vault-ip-refresh.tfplan" >"$local_dir/vault-ip-refresh-plan.json"
		validate_vault_refresh_plan "$local_dir/vault-ip-refresh-plan.json" "$operator_cidrs" ||
			fail 'Vault IP refresh plan contains unexpected changes; no targeted plan was applied'
		vaults=$(jq -er '[.resource_changes[] | select(.mode == "managed" and
      .type == "azurerm_key_vault" and .name == "github") | .change.after.name] | join("\n")' \
			"$local_dir/vault-ip-refresh-plan.json")
		tf apply -input=false "$local_dir/vault-ip-refresh.tfplan"
		while IFS= read -r vault; do
			for ((attempt = 1; attempt <= 12; attempt++)); do
				if az keyvault certificate show --vault-name "$vault" --name arc-vault-client-cert \
					--only-show-errors --output none; then
					break
				fi
				((attempt < 12)) ||
					fail "Vault $vault is still inaccessible; investigate its firewall and permissions before retrying"
				printf 'Waiting for Key Vault access to propagate (%s/12).\n' "$attempt" >&2
				sleep 10
			done
		done <<<"$vaults"
	fi
	tf plan -input=false "${var_args[@]}" "-out=$local_dir/bootstrap.tfplan"
	tf show -json "$local_dir/bootstrap.tfplan" >"$local_dir/bootstrap-plan.json"
	# Replacing the storage account while state is hosted there is unsafe.
	# Use the reviewed saved plan so the applied changes match this inspection.
	jq -e '[.resource_changes[]? | select(.mode=="managed") |
    .change.actions[] | select(.=="delete")] | length==0' \
		"$local_dir/bootstrap-plan.json" >/dev/null ||
		fail 'Apply would delete/replace bootstrap resources; explicit cleanup is required'
	[[ $(jq -er '.variables.github_repository.value' "$local_dir/bootstrap-plan.json") == "$repository" ]] ||
		fail 'The planned GitHub repository differs from the preflight target'
	jq '.variables | map_values(.value)' "$local_dir/bootstrap-plan.json" \
		>"$local_dir/bootstrap-resolved.tfvars.json"
	ensure_host_encryption
	tf apply -input=false "$local_dir/bootstrap.tfplan"
	tf output -json >"$local_dir/bootstrap-outputs.json"
	info="$local_dir/bootstrap-outputs.json"
	# Azure's backend writes an initial empty state during first initialization.
	# Do this as the operator: the preview identity intentionally cannot write or
	# lease state, including on the very first plan. Never synthesize state JSON.
	while IFS= read -r environment; do
		storage_account=$(jq -er .bootstrap.value.storage_account "$info")
		exists=$(az storage blob exists --account-name "$storage_account" \
			--container-name "$environment" --name environment.tfstate \
			--auth-mode login --query exists -o tsv)
		if [[ "$exists" == false ]]; then
			TF_DATA_DIR="$local_dir/environment-init-$environment" \
				terraform "-chdir=$root/infra/environment" init -reconfigure \
				-input=false -lockfile=readonly \
				"-backend-config=resource_group_name=$(jq -er .bootstrap.value.resource_group_name "$info")" \
				"-backend-config=storage_account_name=$storage_account" \
				"-backend-config=container_name=$environment" \
				"-backend-config=key=environment.tfstate" \
				"-backend-config=subscription_id=$subscription" \
				"-backend-config=tenant_id=$ARM_TENANT_ID" \
				"-backend-config=use_azuread_auth=true"
			TF_DATA_DIR="$local_dir/environment-init-$environment" \
				terraform "-chdir=$root/infra/environment" state pull >/dev/null
			exists=$(az storage blob exists --account-name "$storage_account" \
				--container-name "$environment" --name environment.tfstate \
				--auth-mode login --query exists -o tsv)
		fi
		[[ "$exists" == true ]] ||
			fail "Terraform did not initialize $environment/environment.tfstate; preserve state and investigate before preview"
	done < <(jq -r '.environments.value | keys[]' "$info")
	if jq -e '.terraform.backend | has("local")' "$override" >/dev/null; then
		jq '{terraform:{backend:{azurerm:(.bootstrap.value | {
      resource_group_name, storage_account_name:.storage_account,
      container_name:.container, key, subscription_id, tenant_id,
      use_azuread_auth:true
    })}}}' "$info" >"$override"
		# Azure backend authentication uses Entra, not the disabled account keys.
		tf init -migrate-state -force-copy -input=false
	fi
	jq '.environments.value' "$info" >"$local_dir/environments.json"
	if [[ "$auth_mode" == app ]]; then
		credential_dir=$(mktemp -d "$local_dir/app-import.XXXXXX")
		trap 'rm -f -- "$credential_dir/app-id" "$credential_dir/installation-id"; rmdir -- "$credential_dir"' EXIT
		trap 'exit 130' INT
		trap 'exit 143' TERM
		printf '%s' "$ARC_DEMO_GH_APP_ID" >"$credential_dir/app-id"
		printf '%s' "$ARC_DEMO_GH_APP_INSTALLATION_ID" >"$credential_dir/installation-id"
	fi
	while IFS= read -r environment; do
		vault_name=$(jq -er --arg name "$environment" '.environments.value[$name].AZURE_KEY_VAULT_NAME' "$info")
		if [[ "$auth_mode" == pat ]]; then
			KEY_VAULT_NAME="$vault_name" ARC_DEMO_GH_PAT="$runner_pat" \
				bash "$root/scripts/bootstrap/import-github-secret.sh" pat
		else
			KEY_VAULT_NAME="$vault_name" bash "$root/scripts/bootstrap/import-github-secret.sh" app \
				"$credential_dir/app-id" "$credential_dir/installation-id" "$ARC_DEMO_GH_APP_KEY_FILE"
		fi
	done < <(jq -r '.environments.value | keys[]' "$info")
	unset runner_pat
	printf '%s\n' 'Bootstrap complete: remote state, identities, vault credentials and GitHub configuration are ready.' \
		'No AKS resources were created. Next: dispatch Deploy, then Demo, then Teardown.'
	exit 0
fi

# Destroy uses existing state, so it must not depend on current OIDC settings.
var_args+=("-var=github_oidc_subject_prefix=repo:$repository")
tf output -json >"$local_dir/bootstrap-outputs.json"
info="$local_dir/bootstrap-outputs.json"
actual_subscription=$(jq -er .bootstrap.value.subscription_id "$info")
actual_prefix=$(jq -er .bootstrap.value.prefix "$info")
[[ "${actual_subscription,,}" == "${subscription,,}" && "$confirmation" == "$actual_prefix" ]] ||
	fail 'Cleanup requires the state subscription and exact CONFIRM_PREFIX'
jq -r '.environments.value[].AZURE_RESOURCE_GROUP' "$info" >"$local_dir/workload-groups.txt"
# A resource-group deletion also removes resources Terraform does not own.
# Check both workload groups and the bootstrap group's live inventory first.
while IFS= read -r group; do
	resources=$(az resource list --subscription "$subscription" --resource-group "$group" -o json)
	jq -e 'length==0' <<<"$resources" >/dev/null ||
		fail "$group still contains resources; destroy workloads first"
	nodes_group="$group-nodes"
	nodes_group_exists=$(az group exists --subscription "$subscription" --name "$nodes_group" -o tsv)
	if [[ "$nodes_group_exists" == true ]]; then
		resources=$(az resource list --subscription "$subscription" --resource-group "$nodes_group" -o json)
		jq -e 'length==0' <<<"$resources" >/dev/null ||
			fail "$nodes_group still contains resources; preserve state/budget and finish workload cleanup first"
	else
		[[ "$nodes_group_exists" == false ]] || fail "Could not determine whether $nodes_group remains"
	fi
done <"$local_dir/workload-groups.txt"

while IFS= read -r container; do
	lease=$(az storage blob show \
		--account-name "$(jq -er .bootstrap.value.storage_account "$info")" \
		--container-name "$container" --name lifecycle.lock --auth-mode login \
		--query properties.lease.state -o tsv)
	[[ "$lease" != leased ]] || fail "An active/interrupted lifecycle lease exists in $container; investigate before cleanup"
done < <(jq -r '.environments.value | keys[]' "$info")

group=$(jq -er .bootstrap.value.resource_group_name "$info")
tf show -json >"$local_dir/bootstrap-inventory.json"
az resource list --subscription "$subscription" --resource-group "$group" -o json \
	>"$local_dir/bootstrap-resources.json"
jq -e --slurpfile actual "$local_dir/bootstrap-resources.json" '
  [.values.root_module.resources[] | select(.mode=="managed") | .values.id |
    select(type=="string") | ascii_downcase] as $owned |
  all($actual[0][]; (.id | ascii_downcase) as $id | $owned | index($id)!=null)
' "$local_dir/bootstrap-inventory.json" >/dev/null ||
	fail 'Unmanaged resources in bootstrap group; refusing cleanup'
storage_account=$(jq -er .bootstrap.value.storage_account "$info")
az storage container list --account-name "$storage_account" --auth-mode login -o json \
	>"$local_dir/state-containers.json"
# A storage-account deletion would also erase unrelated state containers.
jq -e --slurpfile actual "$local_dir/state-containers.json" '
  ((.environments.value | keys) + (.environments.value | keys | map(.+"-plans")) +
   [.bootstrap.value.container] | sort) ==
  ([$actual[0][].name] | sort)
' "$info" >/dev/null || fail 'Unexpected state containers; refusing backend deletion'

# The recovery copy precedes every backend change; destruction runs locally so
# Terraform can still persist state after the remote storage account disappears.
tf state pull >"$local_dir/bootstrap-before-destroy.tfstate"
local_backend
tf init -migrate-state -force-copy -input=false
# Plan against the local backend before deleting the remote account.
tf plan -destroy -input=false "${var_args[@]}" \
	"-out=$local_dir/bootstrap-destroy.tfplan"
tf apply -input=false "$local_dir/bootstrap-destroy.tfplan"
printf '%s\n' 'Bootstrap destroyed. Protected local state snapshots were retained.'
