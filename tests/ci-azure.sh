#!/usr/bin/env bash
# Offline refusal tests: no generated CLIs, token requests or Azure operations.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"

reject() {
	local output
	if output=$(env -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN \
		"$@" bash -c 'set -euo pipefail; source .github/scripts/azure.sh; azure_login_at=0; azure_refresh' 2>&1); then
		printf 'FAIL: Azure authentication accepted an untrusted/incomplete context.\n' >&2
		exit 1
	fi
	[[ "$output" == 'ERROR: fresh Azure authentication requires trusted main-branch GitHub OIDC.' ]] || {
		printf 'FAIL: authentication did not refuse before external operations: %s\n' "$output" >&2
		exit 1
	}
}

reject GITHUB_ACTIONS=false GITHUB_REF=refs/heads/main
reject GITHUB_ACTIONS=true GITHUB_REF=refs/pull/1/merge
reject GITHUB_ACTIONS=true GITHUB_REF=refs/heads/main
printf 'PASS: Azure authentication refuses local, PR and missing-OIDC contexts.\n'
