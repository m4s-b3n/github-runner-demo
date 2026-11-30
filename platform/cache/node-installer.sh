#!/usr/bin/env bash
# DaemonSet reconciler, not an operator installer. It changes only its own GHCR
# hosts file and CA on dedicated demo nodes; containerd itself is never changed
# or restarted. Graceful shutdown restores normal upstream resolution.
set -euo pipefail
: "${NODE_NAME:?}" "${CACHE_IP:?}"
: "${KUBERNETES_SERVICE_HOST:?}" "${KUBERNETES_SERVICE_PORT:?}"
base=/host-certs/ghcr.io
hosts=$base/hosts.toml
ca=$base/runner-cache-ca.pem
marker=$base/.github-runner-demo
label=cache.github-runner-demo/ready
mkdir -p /work
umask 077
# Projected service-account files can disappear before termination hooks run.
# Keep a frequently refreshed copy in the pod's memory-backed emptyDir so the
# last label removal can still authenticate during graceful deletion.
refresh_kubeconfig() {
	local token ca
	token=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)
	ca=$(base64 -w 0 /var/run/secrets/kubernetes.io/serviceaccount/ca.crt)
	cat >/work/kubeconfig.new <<EOF
apiVersion: v1
kind: Config
clusters:
- name: cluster
  cluster:
    server: https://${KUBERNETES_SERVICE_HOST}:${KUBERNETES_SERVICE_PORT}
    certificate-authority-data: $ca
users:
- name: routing
  user:
    token: $token
contexts:
- name: routing
  context: {cluster: cluster, user: routing}
current-context: routing
EOF
	mv /work/kubeconfig.new /work/kubeconfig
}
export KUBECONFIG=/work/kubeconfig
refresh_kubeconfig
exec 9>/work/label.lock
[[ "$CACHE_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || {
	echo 'ERROR: invalid cache IPv4 address' >&2
	exit 1
}
[[ ! -L "$base" && ! -L "$hosts" && ! -L "$ca" && ! -L "$marker" ]] || {
	echo 'ERROR: refusing symlinked node configuration' >&2
	exit 1
}
cat >/work/hosts.toml <<EOF
# managed-by: github-runner-demo cache
server = "https://ghcr.io"
[host."https://$CACHE_IP"]
  capabilities = ["pull", "resolve"]
  ca = "/etc/containerd/certs.d/ghcr.io/runner-cache-ca.pem"
  dial_timeout = "1s"
EOF
cleanup() {
	local status=$?
	trap - EXIT
	rm -f /work/ready
	if ! kubectl label node "$NODE_NAME" "$label-" --overwrite --request-timeout=5s >/dev/null; then
		echo "ERROR: could not remove cache readiness from $NODE_NAME" >&2
		status=1
	fi
	if [[ -f "$marker" ]]; then
		if [[ -f "$hosts" ]] && cmp -s /work/hosts.toml "$hosts"; then
			rm -f "$hosts"
		elif [[ -e "$hosts" ]]; then
			echo 'ERROR: owned hosts file changed externally; preserving it for operator inspection' >&2
			status=1
		fi
		if [[ -f "$ca" ]]; then
			if cmp -s /cache-ca/ca.crt "$ca" ||
				{ [[ -f /work/ca.crt ]] && cmp -s /work/ca.crt "$ca"; }; then
				rm -f "$ca"
			else
				echo 'ERROR: owned CA changed externally; preserving it for operator inspection' >&2
				status=1
			fi
		fi
		if [[ ! -e "$hosts" && ! -e "$ca" ]]; then rm -f "$marker"; fi
	fi
	exit "$status"
}
trap cleanup EXIT
trap 'exit 0' TERM INT
kubectl label node "$NODE_NAME" "$label-" --overwrite --request-timeout=5s >/dev/null
if [[ ! -f "$marker" && (-e "$hosts" || -e "$ca") ]]; then
	echo 'ERROR: unowned registry configuration exists; refusing to overwrite' >&2
	exit 1
fi
config=$(nsenter -t 1 -m -r -- containerd config dump)
path=$(awk '
  /^[[:space:]]*\[plugins\./ { registry = ($0 ~ /containerd.*cri.*registry\]/); next }
  registry && /config_path[[:space:]]*=/ {gsub(/.*=[[:space:]]*|[\047"\r]/, ""); print; exit}
' <<<"$config")
[[ "$path" == /etc/containerd/certs.d ]] || {
	echo 'ERROR: node does not support the configured containerd hosts directory' >&2
	exit 1
}
nsenter -t 1 -n -- curl --noproxy '*' --fail --silent --show-error --max-time 10 \
	--cacert /cache-ca/ca.crt "https://$CACHE_IP/v2/" >/dev/null
mkdir -p "$base"
printf 'github-runner-demo\n' >"$marker"
install -m 644 /cache-ca/ca.crt "$base/.runner-cache-ca.pem.new"
mv "$base/.runner-cache-ca.pem.new" "$ca"
cp /cache-ca/ca.crt /work/ca.crt
install -m 644 /work/hosts.toml "$base/.hosts.toml.new"
mv "$base/.hosts.toml.new" "$hosts"
while :; do
	refresh_kubeconfig
	cmp -s /work/hosts.toml "$hosts" || {
		echo 'ERROR: registry configuration changed externally' >&2
		exit 1
	}
	# Certificate volumes update atomically. Refresh the dedicated trust bundle
	# without touching the OS trust store or disabling certificate verification.
	if ! cmp -s /cache-ca/ca.crt "$ca"; then
		install -m 644 /cache-ca/ca.crt "$base/.runner-cache-ca.pem.new"
		mv "$base/.runner-cache-ca.pem.new" "$ca"
		cp /cache-ca/ca.crt /work/ca.crt
	fi
	flock -x 9
	if [[ -f /work/stopping ]]; then
		flock -u 9
		exit 0
	fi
	kubectl label node "$NODE_NAME" "$label=true" --overwrite --request-timeout=5s >/dev/null
	flock -u 9
	touch /work/ready
	sleep 30 &
	wait "$!"
done
