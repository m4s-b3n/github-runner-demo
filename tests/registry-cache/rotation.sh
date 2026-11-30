#!/usr/bin/env bash
# Forces a server leaf reissue in an isolated test namespace.
set -euo pipefail
# shellcheck source=tests/registry-cache/helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"
cache_test_namespace cache-verify
ns=$CACHE_TEST_NAMESPACE
[[ "${REGISTRY_CACHE_TEST_DESTRUCTIVE:-}" == 1 ]] || {
	echo 'Set REGISTRY_CACHE_TEST_DESTRUCTIVE=1 to acknowledge the test changes' >&2
	exit 1
}
work="tests/registry-cache/.rotation-$$"
mkdir -m 700 "$work"
forward_pid=''
trap 'cleanup_cache_test "$?" "$work" "$forward_pid"' EXIT
serial() {
	kubectl -n "$ns" get secret cache-tls -o json 2>/dev/null |
		jq -r '.data["tls.crt"] | @base64d' | openssl x509 -noout -serial 2>/dev/null
}
before=$(serial)
pod=$(kubectl -n "$ns" get pod -l app=registry-cache -o jsonpath='{.items[0].metadata.uid}')
start_cache_forward "$ns" "$work"
host="registry-cache.$ns.svc"
kubectl -n "$ns" delete secret cache-tls >/dev/null
after=''
for _ in {1..150}; do
	after=$(serial || true)
	if [[ -n "$after" && "$after" != "$before" ]]; then
		served=$(openssl s_client -connect "127.0.0.1:$port" -servername "$host" </dev/null 2>/dev/null |
			openssl x509 -noout -serial 2>/dev/null || true)
		if [[ "$served" == "$after" ]] && curl --noproxy '*' --fail --silent --show-error \
			--cacert "$work/ca.pem" --resolve "$host:$port:127.0.0.1" "https://$host:$port/v2/" >/dev/null; then
			break
		fi
	fi
	sleep 1
done
[[ -n "$after" && "$after" != "$before" && "$served" == "$after" ]] || {
	echo 'NGINX did not load the renewed server certificate' >&2
	exit 1
}
[[ "$(kubectl -n "$ns" get pod -l app=registry-cache -o jsonpath='{.items[0].metadata.uid}')" == "$pod" ]] || {
	echo 'Cache Pod restarted during the rotation test' >&2
	exit 1
}

old_client=$(kubectl -n "$ns" get secret cache-origin-client -o json |
	jq -r '.data["tls.crt"] | @base64d' | openssl x509 -noout -serial)
kubectl -n "$ns" delete secret cache-origin-client >/dev/null
client=''
nginx_client=''
meter_client=''
for _ in {1..150}; do
	client=$(kubectl -n "$ns" get secret cache-origin-client -o json 2>/dev/null |
		jq -r '.data["tls.crt"] | @base64d' | openssl x509 -noout -serial 2>/dev/null || true)
	if [[ -n "$client" && "$client" != "$old_client" ]]; then
		nginx_client=$(kubectl -n "$ns" exec deploy/registry-cache -- cat /tls/origin-client/tls.crt 2>/dev/null |
			openssl x509 -noout -serial 2>/dev/null || true)
		meter_client=$(kubectl -n "$ns" exec deploy/origin-meter -- cat /clients/cache/tls.crt 2>/dev/null |
			openssl x509 -noout -serial 2>/dev/null || true)
		[[ "$nginx_client" == "$client" && "$meter_client" == "$client" ]] && break
	fi
	sleep 1
done
[[ -n "$client" && "$client" != "$old_client" && "$nginx_client" == "$client" && "$meter_client" == "$client" ]] || {
	echo 'New origin client leaf did not reach both Pods' >&2
	exit 1
}
fingerprint=$(kubectl -n "$ns" get secret cache-origin-client -o json |
	jq -r '.data["tls.crt"] | @base64d' | openssl x509 -outform DER | sha256sum | cut -d' ' -f1)
blob=sha256:a123659525265de5952792f1c7d2b0ba9f89397fe2104b80aa4ca11caf2d4d04
curl --noproxy '*' --fail --silent --show-error --cacert "$work/ca.pem" \
	--resolve "$host:$port:127.0.0.1" \
	-o /dev/null "https://$host:$port/v2/stefanprodan/podinfo/blobs/$blob"
kubectl -n "$ns" logs deploy/origin-meter >"$work/origin.jsonl"
jq -se --arg blob "$blob" --arg fingerprint "$fingerprint" \
	'any(.[]; .blob == true and .complete == true and .client_identity == "cache" and
    .client_cert_sha256 == $fingerprint and (.path | endswith($blob)))' "$work/origin.jsonl" >/dev/null
[[ "$(kubectl -n "$ns" get pod -l app=registry-cache -o jsonpath='{.items[0].metadata.uid}')" == "$pod" ]] || {
	echo 'Cache Pod restarted during origin client rotation' >&2
	exit 1
}
echo 'PASS: renewed frontend and origin-client TLS leaves work without an NGINX Pod restart'
