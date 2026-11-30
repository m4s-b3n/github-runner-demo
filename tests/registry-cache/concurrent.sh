#!/usr/bin/env bash
# Requires a fresh cache-verify chart.
set -euo pipefail
# shellcheck source=tests/registry-cache/helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"
cache_test_namespace cache-verify
ns=$CACHE_TEST_NAMESPACE
work="tests/registry-cache/.concurrent-$$"
mkdir -m 700 "$work"
forward_pid=''
pids=()
trap 'cleanup_cache_test "$?" "$work" "${pids[@]}" "$forward_pid"' EXIT
start_cache_forward "$ns" "$work"
host="registry-cache.$ns.svc"
blob=sha256:1431245073d424554892cfeaea74e2756e15ed0675c34e9e61192fed61647b90
url="https://$host:$port/v2/super-linter/super-linter/blobs/$blob"
for n in {1..5}; do
	curl --noproxy '*' --fail --silent --show-error --cacert "$work/ca.pem" \
		--resolve "$host:$port:127.0.0.1" "$url" | sha256sum >"$work/hash-$n" &
	pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid"; done
pids=()
for n in {1..5}; do
	[[ "sha256:$(cut -d' ' -f1 "$work/hash-$n")" == "$blob" ]]
done
kubectl -n "$ns" logs deploy/origin-meter >"$work/origin.jsonl"
jq -se --arg blob "$blob" \
	'[.[] | select(.event == "start" and .blob == true and (.path | endswith($blob)))] | length == 1' \
	"$work/origin.jsonl" >/dev/null
echo 'PASS: concurrent digest requests share one origin transfer'
