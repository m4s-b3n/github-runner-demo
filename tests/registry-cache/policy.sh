#!/usr/bin/env bash
# Requires a fresh isolated chart with maxSize=16m and inactive=30s.
set -euo pipefail
# shellcheck source=tests/registry-cache/helpers.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/helpers.sh"
cache_test_namespace cache-policy
ns=$CACHE_TEST_NAMESPACE
work="tests/registry-cache/.policy-$$"
mkdir -m 700 "$work"
forward_pid=''
trap 'cleanup_cache_test "$?" "$work" "$forward_pid"' EXIT
kubectl -n "$ns" exec deploy/registry-cache -- grep -F 'inactive=30s max_size=16m' /etc/registry-cache/nginx.conf >/dev/null
start_cache_forward "$ns" "$work"
host="registry-cache.$ns.svc"
prefix="https://$host:$port/v2/stefanprodan/podinfo"
fetch() {
	local method=$1 path=$2 expected=$3
	local headers="$work/headers"
	local -a head_args=()
	[[ "$method" == HEAD ]] && head_args=(--head)
	curl --noproxy '*' --fail --silent --show-error --cacert "$work/ca.pem" \
		--resolve "$host:$port:127.0.0.1" "${head_args[@]}" \
		-H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
		-D "$headers" -o /dev/null "$prefix/$path"
	grep -qi "^X-Cache: $expected" "$headers"
}
index=manifests/sha256:b1e974022d6603c8ceea4a05c6ff9d9f4e6bf6a6590fb740251811283458c4ea
leaf=manifests/sha256:e0ca6df12c7a8931fef89253063461c0b04d149eb4bb5663130b25ef4d6d3f62
fetch GET "$index" MISS
fetch GET "$leaf" MISS
for _ in 1 2 3; do
	sleep 20
	fetch HEAD "$index" HIT
done
fetch GET "$leaf" MISS

a=blobs/sha256:4a3854fd47ecc1df63af4af4f830a5bd2de7cb1ab4e4d270c8a0937ab4f7328b
b=blobs/sha256:014e56e613968f73cce0858124ca5fbc601d7888099969a4eea69f31dcd71a53
c=blobs/sha256:a123659525265de5952792f1c7d2b0ba9f89397fe2104b80aa4ca11caf2d4d04
fetch GET "$a" MISS
fetch GET "$b" MISS
fetch HEAD "$a" HIT
fetch GET "$c" MISS
for _ in {1..20}; do
	used=$(kubectl -n "$ns" exec deploy/registry-cache -- du -sk /cache/data | cut -f1)
	[[ "$used" -le 16384 ]] && break
	sleep .5
done
[[ "$used" -le 16384 ]] || {
	echo 'Native cache manager did not reclaim pressure' >&2
	exit 1
}
fetch HEAD "$a" HIT
fetch HEAD "$c" HIT
fetch GET "$b" MISS
echo 'PASS: HEAD refresh preserves hot objects; idle and least-recently-used objects are evicted'
