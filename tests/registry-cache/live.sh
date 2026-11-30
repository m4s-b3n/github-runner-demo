#!/usr/bin/env bash
# Destructive to the selected test cache deployment; never run against production.
set -euo pipefail
# shellcheck source=tests/registry-cache/helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"
cache_test_namespace cache-verify
ns=$CACHE_TEST_NAMESPACE
[[ "${REGISTRY_CACHE_TEST_DESTRUCTIVE:-}" == 1 ]] || {
	echo 'Set REGISTRY_CACHE_TEST_DESTRUCTIVE=1 to acknowledge the test changes' >&2
	exit 1
}
work="tests/registry-cache/.live-$$"
mkdir -m 700 "$work"
forward_pid=''
origin_stopped=0
cleanup() {
	local status=$?
	trap - EXIT
	stop_test_process "$forward_pid"
	if [[ $origin_stopped == 1 ]]; then
		kubectl -n "$ns" scale deploy/origin-meter --replicas=1 >/dev/null || status=1
	fi
	rm -rf -- "$work"
	exit "$status"
}
trap cleanup EXIT
host="registry-cache.$ns.svc"
stop_forward() {
	stop_test_process "$forward_pid"
	forward_pid=''
}
request() {
	curl --noproxy '*' --fail --silent --show-error --cacert "$work/ca.pem" \
		--resolve "$host:$port:127.0.0.1" "$@"
}
start_cache_forward "$ns" "$work"
blob=sha256:4a3854fd47ecc1df63af4af4f830a5bd2de7cb1ab4e4d270c8a0937ab4f7328b
url="https://$host:$port/v2/stefanprodan/podinfo/blobs/$blob"
request -H 'Authorization: Bearer fake-client-secret' -H 'Cookie: fake-client-cookie' \
	-D "$work/cold.headers" -o "$work/blob" "$url"
grep -qi '^X-Cache: MISS' "$work/cold.headers"
[[ "sha256:$(sha256sum "$work/blob" | cut -d' ' -f1)" == "$blob" ]]
bytes=$(wc -c <"$work/blob")
kubectl -n "$ns" logs deploy/origin-meter >"$work/origin.jsonl"
if grep -Eq 'fake-client-secret|fake-client-cookie' "$work/origin.jsonl"; then
	echo 'Client credential leaked to the origin log' >&2
	exit 1
fi
jq -se --arg blob "$blob" --argjson bytes "$bytes" \
	'any(.[]; .complete == true and .status == 200 and .client_identity == "cache" and
    .blob == true and .body_bytes == $bytes and (.path | endswith($blob)))' \
	"$work/origin.jsonl" >/dev/null
request -D "$work/warm.headers" -o /dev/null "$url"
grep -qi '^X-Cache: HIT' "$work/warm.headers"
request -H 'Authorization: Bearer fake-client-secret' -H 'Cookie: fake-client-cookie' \
	-D "$work/fake-auth.headers" -o "$work/fake-auth-blob" "$url"
grep -qi '^X-Cache: HIT' "$work/fake-auth.headers"
cmp "$work/blob" "$work/fake-auth-blob"
request -H 'Range: bytes=100-199' -D "$work/range.headers" -o "$work/range" "$url"
grep -q '^HTTP/1.1 206 ' "$work/range.headers"
dd if="$work/blob" of="$work/expected-range" bs=1 skip=100 count=100 status=none
cmp "$work/range" "$work/expected-range"

cold_blob=sha256:014e56e613968f73cce0858124ca5fbc601d7888099969a4eea69f31dcd71a53
cold_url="https://$host:$port/v2/stefanprodan/podinfo/blobs/$cold_blob"
request -H 'Range: bytes=100-199' -D "$work/cold-range.headers" -o "$work/cold-range" "$cold_url"
grep -q '^HTTP/1.1 206 ' "$work/cold-range.headers"
grep -qi '^X-Cache: MISS' "$work/cold-range.headers"
request -D "$work/cold-range-full.headers" -o "$work/cold-range-full" "$cold_url"
grep -qi '^X-Cache: HIT' "$work/cold-range-full.headers"
[[ "sha256:$(sha256sum "$work/cold-range-full" | cut -d' ' -f1)" == "$cold_blob" ]]
dd if="$work/cold-range-full" of="$work/cold-range-expected" bs=1 skip=100 count=100 status=none
cmp "$work/cold-range" "$work/cold-range-expected"

kubectl -n "$ns" scale deploy/origin-meter --replicas=0 >/dev/null
origin_stopped=1
kubectl -n "$ns" wait --for=delete pod -l app=origin-meter --timeout=90s >/dev/null
request -D "$work/offline.headers" -o /dev/null "$url"
grep -qi '^X-Cache: HIT' "$work/offline.headers"
stop_forward
kubectl -n "$ns" rollout restart deploy/registry-cache >/dev/null
kubectl -n "$ns" rollout status deploy/registry-cache --timeout=120s >/dev/null
start_cache_forward "$ns" "$work"
url="https://$host:$port/v2/stefanprodan/podinfo/blobs/$blob"
request -D "$work/restart.headers" -o "$work/restart-blob" "$url"
grep -qi '^X-Cache: HIT' "$work/restart.headers"
cmp "$work/blob" "$work/restart-blob"
kubectl -n "$ns" scale deploy/origin-meter --replicas=1 >/dev/null
origin_stopped=0
kubectl -n "$ns" rollout status deploy/origin-meter --timeout=120s >/dev/null
if kubectl -n "$ns" logs deploy/registry-cache | grep -Eq 'fake-client-secret|fake-client-cookie'; then
	echo 'Client credential leaked to the access log' >&2
	exit 1
fi
echo "PASS: metered digest MISS/HIT, cold/warm ranges, origin-independent hit and persistent restart ($bytes bytes)"
