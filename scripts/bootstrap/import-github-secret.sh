#!/usr/bin/env bash
# Internal bootstrap helper: import GitHub App credentials or a PAT to an existing
# Key Vault. Reads App files or ARC_DEMO_GH_PAT; never passes credentials as CLI arguments.
# Dependencies: Bash, jq, OpenSSL, GNU coreutils and Azure CLI with secret-set access.
# No Azure resources are created; each successful write creates a new secret version.
set +x
set -euo pipefail
umask 077

usage() {
	cat <<'HELP'
Usage: KEY_VAULT_NAME=... bash scripts/bootstrap/import-github-secret.sh app APP_ID_FILE INSTALLATION_ID_FILE PRIVATE_KEY_PEM
       KEY_VAULT_NAME=... ARC_DEMO_GH_PAT=... bash scripts/bootstrap/import-github-secret.sh pat

Import one secret into an already-created Azure Key Vault:
  arc-github-app         JSON containing App credentials OR github_token

Bootstrap generates the separate vault-reader client certificate in Key Vault.
Normal setup calls this helper automatically from scripts/bootstrap.sh.
Keep the App private PEM outside Git and readable only by the operator
(chmod 600). The JSON is uploaded with `az keyvault secret set --file`; values
are not placed in Terraform, Helm values, command-line values or logs.

Before creating billable AKS resources, validate that the App can mint an
installation token and register at the target repository with
scripts/bootstrap/check-github-auth.sh. PAT requires ARC_DEMO_GH_PAT and no App files.
The historical vault secret name is retained for compatibility in both modes.
Set either KEY_VAULT_NAME or AZURE_KEY_VAULT_NAME to the bootstrap output.
Required permission: Key Vault Secrets Officer (or equivalent set permission)
on the named vault, plus network access allowed by the vault firewall.
Re-running creates new versions. ARC is not installed by this script.
HELP
}

fail() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
	usage
	exit 0
fi
[[ $# -ge 1 ]] || {
	usage >&2
	fail 'Select app or pat'
}
auth_mode=$1
shift
case "$auth_mode" in
app) [[ $# == 3 ]] || fail 'Provide the App ID, installation ID and App private key files' ;;
pat)
	[[ $# == 0 && "${ARC_DEMO_GH_PAT:-}" =~ ^[A-Za-z0-9_]+$ ]] ||
		fail 'Set ARC_DEMO_GH_PAT to a nonempty PAT without whitespace; no App files are needed'
	;;
*) fail 'Select app or pat explicitly' ;;
esac

command -v az >/dev/null 2>&1 || fail 'Missing required command: az'
command -v jq >/dev/null 2>&1 || fail 'Missing required command: jq'
: "${KEY_VAULT_NAME:=${AZURE_KEY_VAULT_NAME:-}}"
: "${KEY_VAULT_NAME:?Set KEY_VAULT_NAME or AZURE_KEY_VAULT_NAME to the bootstrap vault name}"
[[ "$KEY_VAULT_NAME" =~ ^[A-Za-z][A-Za-z0-9-]{1,22}[A-Za-z0-9]$ ]] ||
	fail 'KEY_VAULT_NAME must be a valid 3-24 character Azure Key Vault name'

if [[ "$auth_mode" == app ]]; then
	command -v openssl >/dev/null 2>&1 || fail 'Missing required command: openssl'
	app_id_file=$1
	installation_id_file=$2
	private_key_file=$3
	for file in "$app_id_file" "$installation_id_file" "$private_key_file"; do
		[[ -f "$file" && -r "$file" ]] || fail "Secret source file is missing or unreadable: $file"
	done
	private_key_file=$(realpath -- "$private_key_file")
	root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
	[[ "$private_key_file" != "$root/"* && "$(stat -c %u "$private_key_file")" == "$(id -u)" ]] ||
		fail 'The private PEM must be an operator-owned file outside the checkout'
	key_mode=$(stat -c '%a' "$private_key_file")
	(((8#$key_mode & 077) == 0)) ||
		fail 'Private PEM permissions must exclude group/other access (chmod 600)'

	app_id=$(<"$app_id_file")
	installation_id=$(<"$installation_id_file")
	[[ "$app_id" =~ ^[1-9][0-9]*$ ]] || fail 'App ID file must contain a positive numeric GitHub App ID'
	[[ "$installation_id" =~ ^[1-9][0-9]*$ ]] || fail 'Installation ID file must contain a positive numeric GitHub App installation ID'
	((${#installation_id} <= 15)) || fail 'Installation ID is too large to encode safely as JSON'
	grep -Eq '^-----BEGIN (RSA )?PRIVATE KEY-----$' "$private_key_file" ||
		fail 'Private key file is not a PEM RSA private key'
	grep -Eq '^-----END (RSA )?PRIVATE KEY-----$' "$private_key_file" ||
		fail 'Private key PEM is missing its matching end marker'
	openssl rsa -in "$private_key_file" -passin pass: -check -noout >/dev/null ||
		fail 'The App key must be a valid unencrypted RSA private key downloaded from GitHub'
fi

az account show --query id --output tsv >/dev/null 2>&1 ||
	fail 'Azure CLI is not logged in; run az login with the intended operator identity'
az keyvault secret list --vault-name "$KEY_VAULT_NAME" \
	--query '[].id' --output none >/dev/null ||
	fail 'Key Vault is unavailable. Check its name, firewall allowlist, and secret-list/set permission.'

credential_json() {
	if [[ "$auth_mode" == pat ]]; then
		jq -cn '{github_token: env.ARC_DEMO_GH_PAT}'
	else
		jq -cn --arg id "$app_id" --argjson installation "$installation_id" --rawfile key "$private_key_file" \
			'{github_app_id:$id,github_app_installation_id:$installation,github_app_private_key:$key}'
	fi
}
credential_json |
	az keyvault secret set --vault-name "$KEY_VAULT_NAME" \
		--name arc-github-app --file /dev/stdin --output none
printf 'Imported GitHub %s credentials into Key Vault %s.\n' "$auth_mode" "$KEY_VAULT_NAME"
printf '%s\n' 'GitHub credentials are ready for the Deploy workflow.'
