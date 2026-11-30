#!/usr/bin/env bash
# Shared safety guards and owned process handling for isolated cache tests.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"

cache_test_namespace() {
	local prefix=$1
	: "${KUBECONFIG:?set KUBECONFIG to the isolated test cluster}"
	: "${CACHE_TEST_NAMESPACE:?set CACHE_TEST_NAMESPACE to an isolated test namespace}"
	[[ "$prefix" == cache-verify || "$prefix" == cache-policy ]] &&
		[[ "$CACHE_TEST_NAMESPACE" =~ ^$prefix(-[a-z0-9-]+)?$ ]] || {
		echo 'Refusing to run against a non-test namespace' >&2
		exit 1
	}
}

stop_test_process() {
	local pid=$1
	if [[ -n "$pid" ]]; then
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
	fi
}

cleanup_cache_test() {
	local status=$1 work=$2 pid
	shift 2
	trap - EXIT
	for pid in "$@"; do stop_test_process "$pid"; done
	rm -rf -- "$work"
	exit "$status"
}

start_cache_forward() {
	local namespace=$1 work=$2
	kubectl -n "$namespace" get secret cache-server-ca -o json |
		jq -r '.data["tls.crt"] | @base64d' >"$work/ca.pem"
	kubectl -n "$namespace" port-forward --address 127.0.0.1 service/registry-cache :443 >"$work/forward.log" 2>&1 &
	forward_pid=$!
	port=''
	for _ in {1..100}; do
		port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) ->.*/\1/p' "$work/forward.log" | head -1)
		[[ -n "$port" ]] && break
		kill -0 "$forward_pid"
		sleep .1
	done
	[[ -n "$port" ]] || {
		echo 'Port forward did not start' >&2
		exit 1
	}
}
