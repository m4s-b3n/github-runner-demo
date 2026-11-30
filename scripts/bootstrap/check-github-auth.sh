#!/usr/bin/env bash
# Operator preflight BEFORE creating billable AKS. Validates the actual GitHub
# App installation or PAT against the runner-registration API, including
# personally owned repositories, rather than inferring access from owner type.
# Dependencies: Bash, openssl, curl, jq, GNU stat/realpath, date. Reads the PEM
# locally; only a signed short-lived JWT is sent to GitHub over verified TLS.
# Creates a short-lived registration token, NOT a runner; never prints tokens.
# Keep the PEM outside the checkout with owner-only permissions.
set +x
set -euo pipefail
umask 077
if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
	printf '%s\n' \
		'Usage: check-github-auth.sh app OWNER/REPO APP_ID INSTALLATION_ID /outside/checkout/key.pem' \
		'       ARC_DEMO_GH_PAT=... check-github-auth.sh pat OWNER/REPO' \
		'Checks repository runner registration; creates no runner and prints no credentials.'
	exit 0
fi
fail() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}
[[ $# -ge 2 ]] || fail 'Select app or pat and provide the repository'
auth_mode=$1 repository=$2
[[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || fail 'Use an exact repository'
case "$auth_mode" in
app)
	[[ $# == 5 ]] || fail 'Provide repository, numeric App/installation IDs and local PEM path'
	app_id=$3 installation=$4
	key=$(realpath -e -- "$5")
	root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
	[[ "$app_id" =~ ^[1-9][0-9]*$ && "$installation" =~ ^[1-9][0-9]*$ ]] || fail 'Use numeric IDs'
	[[ -f "$key" && "$key" != "$root/"* && "$(stat -c %u "$key")" == "$(id -u)" ]] ||
		fail 'The PEM must be an operator-owned file outside the checkout'
	mode=$(stat -c %a "$key")
	(((8#$mode & 077) == 0)) || fail 'Restrict the PEM with chmod 600'
	;;
pat)
	[[ $# == 2 && "${ARC_DEMO_GH_PAT:-}" =~ ^[A-Za-z0-9_]+$ ]] ||
		fail 'Set ARC_DEMO_GH_PAT to a nonempty PAT without whitespace; provide only the repository'
	;;
*) fail 'Select app or pat explicitly' ;;
esac
work=$(mktemp -d)
trap 'rm -f -- "$work/request.conf" "$work/response"; rmdir -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
request() {
	local method=$1 url=$2 bearer=$3 body=${4:-}
	printf 'header = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github+json"\nheader = "X-GitHub-Api-Version: 2026-03-10"\n' \
		"$bearer" >"$work/request.conf"
	if [[ -n "$body" ]]; then
		curl --fail-with-body --silent --show-error --proto '=https' --max-time 30 \
			--config "$work/request.conf" --request "$method" --data "$body" "$url" >"$work/response"
	else
		curl --fail-with-body --silent --show-error --proto '=https' --max-time 30 \
			--config "$work/request.conf" --request "$method" "$url" >"$work/response"
	fi
}
if [[ "$auth_mode" == app ]]; then
	b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
	now=$(date +%s)
	header=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
	payload=$(jq -cn --arg iss "$app_id" --argjson now "$now" \
		'{iat:($now-60),exp:($now+540),iss:$iss}' | tr -d '\n' | b64url)
	signature=$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -sign "$key" | b64url)
	jwt="$header.$payload.$signature"
	body=$(jq -cn --arg repo "${repository#*/}" \
		'{repositories:[$repo],permissions:{administration:"write"}}')
	if ! request POST "https://api.github.com/app/installations/$installation/access_tokens" "$jwt" "$body"; then
		jq -r '.message // "GitHub did not return an API error object"' "$work/response" >&2
		fail 'App authentication/installation failed; check the IDs, key, installation and approved permissions'
	fi
	token=$(jq -er .token "$work/response")
else
	token=$ARC_DEMO_GH_PAT
fi
if ! request POST "https://api.github.com/repos/$repository/actions/runners/registration-token" "$token"; then
	jq -r '.message // "GitHub did not return an API error object"' "$work/response" >&2
	fail 'GitHub authentication cannot register repository runners; check permissions, expiry and repository access'
fi
jq -e '(.token|type)=="string" and (.expires_at|type)=="string"' "$work/response" >/dev/null
printf 'PASS: GitHub %s authentication can register runners for %s; no runner was created.\n' "$auth_mode" "$repository"
