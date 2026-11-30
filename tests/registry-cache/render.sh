#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"
work="tests/registry-cache/.render-$$"
mkdir -m 700 "$work"
trap 'rm -rf -- "$work"' EXIT

helm lint platform/registry-cache --set-file meterCode=platform/benchmark/meter.js >/dev/null
helm template registry-cache platform/registry-cache -n platform-system \
	--set-file meterCode=platform/benchmark/meter.js >"$work/prod"
helm template registry-cache-bench platform/registry-cache -n platform-system \
	--set-file meterCode=platform/benchmark/meter.js \
	--set namespace=cache-bench --set createNamespace=true --set benchmark.enabled=true \
	--set nginx.clusterIP= --set meter.originIP= --set meter.peerIP= >"$work/bench"

grep -q 'metadata: {name: registry-cache, namespace: cache}' "$work/prod"
grep -q 'clusterIP: "10.0.80.80"' "$work/prod"
grep -q 'clusterIP: "10.0.80.81"' "$work/prod"
grep -q 'ipBlock: {cidr: "10.100.0.0/22"}' "$work/prod"
grep -q 'kubernetes.io/metadata.name: arc-buildkit' "$work/prod"
grep -q 'inactive=720h max_size=1000000000000' "$work/prod"
grep -q 'storage: "1024Gi"' "$work/prod"
grep -q 'storageClassName: "arc-cache-premium-v2"' "$work/prod"
grep -q 'fsGroupChangePolicy: OnRootMismatch' "$work/prod"
grep -q 'command: \[nginx, -c, /etc/registry-cache/nginx.conf' "$work/prod"
grep -Fq "proxy_pass http://127.0.0.1:8081\$uri;" "$work/prod"
grep -Fq "proxy_pass https://origin_meter\$uri;" "$work/prod"
grep -q 'proxy_cache_lock_timeout 600s;' "$work/prod"
grep -q 'proxy_cache_lock_age 600s;' "$work/prod"
grep -q 'proxy_ssl_verify on;' "$work/prod"
grep -q 'name: METER_TOKEN_ENABLED, value: "true"' "$work/prod"
absent() {
	if grep -q "$1" "$2"; then
		printf 'Unexpected chart content: %s\n' "$1" >&2
		exit 1
	fi
}
absent '^kind: Namespace$' "$work/prod"
absent 'metadata: {name: peer-meter,' "$work/prod"
absent 'proxy_pass https://ghcr' "$work/prod"
absent 'pkg-containers.githubusercontent.com:443' "$work/prod"
grep -q '^  name: cache-bench$' "$work/bench"
grep -q 'metadata: {name: peer-meter, namespace: cache-bench}' "$work/bench"
grep -q 'ssl_verify_client on;' "$work/bench"
grep -q 'cache=/clients/cache/tls.crt,receiver=/clients/receiver/tls.crt' "$work/bench"
grep -q 'name: METER_UPSTREAM_CLIENT_KEY, value: /upstream-client/tls.key' "$work/bench"
absent 'namespace: platform-system' "$work/bench"
absent 'clusterIP: "10.0.80.' "$work/bench"
if helm template bad platform/registry-cache --set-file meterCode=platform/benchmark/meter.js \
	--set-string 'nginx.maxSize=1;return 200' >/dev/null 2>&1; then
	echo 'Unsafe cache size accepted' >&2
	exit 1
fi
mkdir "$work/config" "$work/tls"
chmod 755 "$work/config" "$work/tls"
helm template registry-cache platform/registry-cache --set-file meterCode=platform/benchmark/meter.js \
	--show-only templates/configmap.yaml |
	kubectl patch --local --type merge -p '{}' -f - -o json |
	jq -r 'select(.metadata.name == "registry-cache-config") | .data["nginx.conf"]' >"$work/config/nginx.conf"
cp platform/registry-cache/files/auth.js "$work/config/auth.js"
image=$(helm template registry-cache platform/registry-cache --set-file meterCode=platform/benchmark/meter.js \
	--show-only templates/cache.yaml |
	kubectl patch --local --type merge -p '{}' -f - -o json |
	jq -er 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image')
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
	-subj '/CN=registry-cache-render' -keyout "$work/tls/tls.key" -out "$work/tls/tls.crt" \
	>"$work/openssl.log" 2>&1
# The outer scratch directory remains mode 700; only this container sees the leaf mount.
chmod 644 "$work/tls/tls.key"
docker run --rm --read-only --user 10001:10001 --cap-drop ALL --security-opt no-new-privileges \
	--tmpfs /tmp:uid=10001,gid=10001 --tmpfs /cache:uid=10001,gid=10001 \
	--add-host origin-meter.cache.svc:127.0.0.1 \
	--mount "type=bind,source=$root/$work/config,target=/etc/registry-cache,readonly" \
	--mount "type=bind,source=$root/$work/tls,target=/tls/frontend,readonly" \
	--mount "type=bind,source=$root/$work/tls,target=/tls/origin-ca,readonly" \
	--mount "type=bind,source=$root/$work/tls,target=/tls/origin-client,readonly" \
	--entrypoint nginx "$image" -t -c /etc/registry-cache/nginx.conf
printf 'PASS: production and isolated benchmark chart contracts\n'
