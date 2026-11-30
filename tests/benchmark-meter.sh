#!/usr/bin/env bash
# Opt-in live GHCR test; writes only beneath the checkout and removes secrets.
# Requires node (v22+), curl, jq and openssl; no Docker or Kubernetes.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work="$root/tests/.benchmark-meter-$$"
mkdir -m 700 -- "$work"
pid=''
cleanup() {
	if [[ -n "$pid" ]]; then
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
	fi
	rm -rf -- "$work"
}
trap cleanup EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=localhost' \
	-addext 'subjectAltName=DNS:localhost' -keyout "$work/key" -out "$work/cert" \
	>"$work/openssl.log" 2>&1
METER_BIND=127.0.0.1 METER_LISTEN_PORT=0 METER_UPSTREAM=https://ghcr.io METER_TLS_KEY="$work/key" \
	METER_TLS_CERT="$work/cert" METER_CLIENT_CA_FILES="$work/cert" \
	METER_CLIENT_IDENTITIES="receiver=$work/cert" METER_TOKEN_ENABLED=true \
	NODE_USE_ENV_PROXY=1 node "$root/platform/benchmark/meter.js" \
	>"$work/meter.log" 2>"$work/error.log" &
pid=$!
port=''
tls=(--cacert "$work/cert" --cert "$work/cert" --key "$work/key")
for _ in {1..100}; do
	port=$(jq -ser '[.[] | select(.event=="ready") | .port][0] // empty' "$work/meter.log" 2>/dev/null || true)
	if [[ -n "$port" ]] && curl --silent "${tls[@]}" "https://localhost:$port/v2/" >/dev/null; then break; fi
	kill -0 "$pid"
	sleep .1
done
[[ -n "$port" ]] || {
	printf 'FAIL: meter did not become ready\n' >&2
	exit 1
}
node - "$root" "$work" "$port" <<'NODE'
const fs = require('node:fs');
const [root, work, port] = process.argv.slice(2);
const {verifyTag} = require(`${root}/platform/benchmark/benchmark`);
verifyTag(`https://localhost:${port}`, {
  ca: fs.readFileSync(`${work}/cert`), cert: fs.readFileSync(`${work}/cert`), key: fs.readFileSync(`${work}/key`)
}).then(value => console.log(`PASS: live GHCR v9 tag matches ${value}`),
  error => { console.error(error.message); process.exitCode = 1; });
NODE
token=$(curl --fail --silent --show-error --get --data-urlencode 'service=ghcr.io' \
	--data-urlencode 'scope=repository:stefanprodan/podinfo:pull' \
	https://ghcr.io/token | jq -er .token)
digest=sha256:fa2f27c1a8561097e5144bfc0853eba6054d743b68b03de4cad4675616ddefb0
curl --fail --silent --show-error "${tls[@]}" \
	-H "Authorization: Bearer $token" \
	-H 'Accept: application/vnd.oci.image.index.v1+json' \
	"https://localhost:$port/v2/stefanprodan/podinfo/manifests/$digest" >"$work/index"
manifest=$(jq -er '.manifests[] | select(.platform.os=="linux" and .platform.architecture=="amd64") | .digest' "$work/index" | head -1)
curl --fail --silent --show-error "${tls[@]}" \
	-H "Authorization: Bearer $token" \
	-H 'Accept: application/vnd.oci.image.manifest.v1+json' \
	"https://localhost:$port/v2/stefanprodan/podinfo/manifests/$manifest" >"$work/manifest"
blob=$(jq -er '[.layers[] | select(.size>=1000000)] | min_by(.size) | .digest' "$work/manifest")
curl --fail --silent --show-error "${tls[@]}" \
	-H "Authorization: Bearer $token" \
	"https://localhost:$port/v2/stefanprodan/podinfo/blobs/$blob" >"$work/blob"
actual=$(wc -c <"$work/blob")
[[ "$actual" -gt 0 ]]
checksum=$(sha256sum "$work/blob")
[[ "sha256:${checksum%% *}" == "$blob" ]]
# Logging happens when the response stream closes, just after curl returns.
for _ in {1..100}; do
	if jq -se --arg blob "$blob" --argjson bytes "$actual" \
		'any(.[]; .blob and (.path | endswith($blob)) and .complete and .status==200 and .redirects>0 and .body_bytes==$bytes)' \
		"$work/meter.log" >/dev/null; then break; fi
	sleep .1
done
jq -se --arg blob "$blob" --argjson bytes "$actual" \
	'any(.[]; .blob and (.path | endswith($blob)) and .complete and .status==200 and .redirects>0 and .body_bytes==$bytes)' \
	"$work/meter.log" >/dev/null
jq -se --arg blob "$blob" \
	'any(.[]; .manifest_valid==true and (.manifest_layers // [] | index($blob)) != null)' \
	"$work/meter.log" >/dev/null
if grep -Fq "$token" "$work/meter.log" || grep -q '?' "$work/meter.log"; then
	printf 'FAIL: credential or signed query in meter log\n' >&2
	exit 1
fi
printf 'PASS: GHCR redirected blob streamed and measured (%s bytes)\n' "$actual"
