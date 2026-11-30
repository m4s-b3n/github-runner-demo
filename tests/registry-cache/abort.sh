#!/usr/bin/env bash
# Requires a fresh cache-verify chart and a running origin-meter.
set -euo pipefail
# shellcheck source=tests/registry-cache/helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"
cache_test_namespace cache-verify
ns=$CACHE_TEST_NAMESPACE
work="tests/registry-cache/.abort-$$"
mkdir -m 700 "$work"
cache_pid=''
origin_pid=''
trap 'cleanup_cache_test "$?" "$work" "$cache_pid" "$origin_pid"' EXIT
kubectl -n "$ns" get secret cache-server-ca -o json | jq -r '.data["tls.crt"] | @base64d' >"$work/ca.pem"
kubectl -n "$ns" get secret cache-origin-client -o json | jq -r '.data["tls.crt"] | @base64d' >"$work/client.crt"
kubectl -n "$ns" get secret cache-origin-client -o json | jq -r '.data["tls.key"] | @base64d' >"$work/client.key"
chmod 600 "$work/client.key"
kubectl -n "$ns" port-forward --address 127.0.0.1 service/registry-cache :443 >"$work/cache-forward.log" 2>&1 &
cache_pid=$!
kubectl -n "$ns" port-forward --address 127.0.0.1 service/origin-meter :443 >"$work/origin-forward.log" 2>&1 &
origin_pid=$!
for _ in {1..100}; do
	cache_port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) ->.*/\1/p' "$work/cache-forward.log" | head -1)
	origin_port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) ->.*/\1/p' "$work/origin-forward.log" | head -1)
	[[ -n "$cache_port" && -n "$origin_port" ]] && break
	kill -0 "$cache_pid" "$origin_pid"
	sleep .1
done
[[ -n "$cache_port" && -n "$origin_port" ]] || {
	echo 'Port forwards did not start' >&2
	exit 1
}
cache_host="registry-cache.$ns.svc"
origin_host="origin-meter.$ns.svc"
blob=sha256:1431245073d424554892cfeaea74e2756e15ed0675c34e9e61192fed61647b90
url="https://$cache_host:$cache_port/v2/super-linter/super-linter/blobs/$blob"
set +e
curl --noproxy '*' --silent --show-error --cacert "$work/ca.pem" \
	--resolve "$cache_host:$cache_port:127.0.0.1" --limit-rate 1k --max-time 3 \
	-o /dev/null "$url" 2>"$work/abort.stderr"
result=$?
set -e
[[ $result == 28 ]] || {
	echo "Expected client timeout, got $result" >&2
	cat "$work/abort.stderr" >&2
	exit 1
}
aborted=$(date -u +'%Y-%m-%dT%H:%M:%S.%3NZ')
for _ in {1..50}; do
	kubectl -n "$ns" logs deploy/origin-meter >"$work/origin.jsonl"
	if jq -se --arg blob "$blob" \
		'any(.[]; .blob == true and .event == "start" and (.path | endswith($blob)))' \
		"$work/origin.jsonl" >/dev/null; then break; fi
	sleep .1
done
jq -se --arg blob "$blob" \
	'any(.[]; .blob == true and .event == "start" and (.path | endswith($blob)))' \
	"$work/origin.jsonl" >/dev/null
marker=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
curl --noproxy '*' --fail --silent --show-error --cacert "$work/ca.pem" \
	--cert "$work/client.crt" --key "$work/client.key" \
	--resolve "$origin_host:$origin_port:127.0.0.1" -H "x-benchmark-marker: $marker" \
	"https://$origin_host:$origin_port/__benchmark/barrier" | jq -e --arg marker "$marker" '.marker == $marker' >/dev/null
kubectl -n "$ns" logs deploy/origin-meter >"$work/origin.jsonl"
jq -se --arg blob "$blob" --arg aborted "$aborted" \
	'any(.[]; .blob == true and .event == "start" and (.path | endswith($blob))) and
   any(.[]; .blob == true and (.path | endswith($blob)) and
      (.complete == true or .complete == false) and .started <= $aborted and .completed >= $aborted)' \
	"$work/origin.jsonl" >/dev/null
curl --noproxy '*' --fail --silent --show-error --cacert "$work/ca.pem" \
	--resolve "$cache_host:$cache_port:127.0.0.1" -D "$work/after.headers" -o "$work/after" "$url"
[[ "sha256:$(sha256sum "$work/after" | cut -d' ' -f1)" == "$blob" ]]
grep -i '^X-Cache:' "$work/after.headers"
echo 'PASS: aborted client, origin drain and subsequent digest integrity'
