#!/usr/bin/env bash
# Sourced by the CI environment/platform helpers. Azure's infinite lease serializes
# Terraform/platform transaction, without queued ARC jobs blocking teardown.
# Requires the bootstrap-created lifecycle.lock blob and native Azure CLI.
# Never breaks a lease: after an untrappable runner loss, an operator
# must verify no mutation is running before explicitly releasing/breaking it.
# The caller must release the lease from its EXIT trap, including on failure.
if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
	printf '%s\n' 'Internal CI helper: fresh GitHub OIDC login and Azure blob lifecycle serialization.' \
		'No automatic lease breaking. See docs/bootstrap.md for interrupted-run recovery.'
	exit 0
fi

azure_login_at=-240
azure_refresh() {
	set +x
	[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/main &&
		-n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]] || {
		printf 'ERROR: fresh Azure authentication requires trusted main-branch GitHub OIDC.\n' >&2
		return 1
	}
	if ((SECONDS - azure_login_at < 240)); then return 0; fi
	local response assertion
	# Azure CLI cannot renew an expired GitHub assertion. Request a fresh one
	# after long applies/lease waits, including before cleanup. Keep the GitHub
	# request bearer off argv; only the short-lived assertion uses Azure's native
	# login argument, as in azure/login. No App key is involved.
	response=$(printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" |
		curl --fail --silent --show-error --proto '=https' --max-time 30 --header @- \
			"${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=api%3A%2F%2FAzureADTokenExchange") || return
	if ! assertion=$(jq -er '.value | select(type=="string" and length>0)' <<<"$response"); then
		printf 'ERROR: GitHub returned no OIDC assertion; refusing Azure authentication.\n' >&2
		return 1
	fi
	printf '::add-mask::%s\n' "$assertion"
	az login --service-principal --username "$AZURE_CLIENT_ID" --tenant "$AZURE_TENANT_ID" \
		--federated-token "$assertion" --output none || return
	az account set --subscription "$AZURE_SUBSCRIPTION_ID" || return
	azure_login_at=$SECONDS
}

lifecycle_acquire() {
	local error_file="$RUNNER_TEMP/lifecycle-lease-error" started=$SECONDS
	lifecycle_lease=""
	while :; do
		azure_refresh || return
		if lifecycle_lease=$(az storage blob lease acquire \
			--account-name "$TF_STATE_ACCOUNT" --container-name "$TF_STATE_CONTAINER" \
			--blob-name lifecycle.lock --lease-duration -1 --auth-mode login \
			--only-show-errors --output tsv 2>"$error_file"); then break; fi
		if ! grep -q 'LeaseAlreadyPresent' "$error_file"; then
			cat "$error_file" >&2
			return 1
		fi
		if ((SECONDS - started >= 3600)); then
			printf 'ERROR: lifecycle lease still held after one hour; inspect the active run before operator recovery.\n' >&2
			return 1
		fi
		printf 'Another lifecycle operation holds the lease; waiting safely.\n'
		sleep 20
	done
	rm -f -- "$error_file"
	[[ -n "$lifecycle_lease" ]]
}

lifecycle_release() {
	[[ -n "${lifecycle_lease:-}" ]] || return 0
	azure_refresh || return
	az storage blob lease release --account-name "$TF_STATE_ACCOUNT" \
		--container-name "$TF_STATE_CONTAINER" --blob-name lifecycle.lock \
		--lease-id "$lifecycle_lease" --auth-mode login --only-show-errors --output none
}
