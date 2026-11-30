#!/usr/bin/env bash
# Trusted hosted CI bridge to the restricted PUBLIC AKS API using Entra/RBAC.
# Dependencies: Azure CLI OIDC login, kubectl, jq, curl, azd and kubelogin,
# installed by pinned workflow setup actions. Flux owns all platform releases.
# Adds only this runner's observed IPv4 /32, never GitHub's shared address ranges;
# restores the original CIDRs on trapped exit. Kubeconfig is temporary and uses
# Azure CLI tokens, not local accounts/admin certificates or App credentials.
# Caller MUST hold lifecycle.lock across this operation. A hard runner loss
# requires checking/restoring CIDRs; next Terraform apply also restores them.
set -euo pipefail
umask 077
if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
	printf '%s\n' 'Usage: platform.sh deploy|teardown (internal CI lifecycle helper)' \
		'Uses a temporary single-host API allowlist entry and Entra login; no Run Command.' \
		'Caller must hold the Azure lifecycle lease. No App credentials leave Key Vault delivery.'
	exit 0
fi
fail() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}
[[ $# == 1 && "$1" =~ ^(deploy|teardown)$ ]] || fail 'Select deploy or teardown'
[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/main ]] ||
	fail 'Platform control runs only in trusted main-branch CI'
action=$1
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck source=.github/scripts/azure.sh
source "$root/.github/scripts/azure.sh"
azure_refresh
[[ -n "${AZURE_RESOURCE_GROUP:-}" && -n "${AZURE_TENANT_ID:-}" ]] || fail 'Missing Azure environment configuration'
cluster="${AZURE_RESOURCE_GROUP}-aks"
inventory=$(az resource list --resource-group "$AZURE_RESOURCE_GROUP" \
	--resource-type Microsoft.ContainerService/managedClusters -o json)
if ! jq -e --arg name "$cluster" 'any(.[];.name==$name)' <<<"$inventory" >/dev/null; then
	[[ "$action" == teardown ]] || fail 'AKS does not exist; deploy the reviewed Terraform plan first'
	printf 'No AKS resource remains; skipping Kubernetes cleanup.\n'
	exit 0
fi
for tool in azd kubelogin kubectl az jq curl; do
	command -v "$tool" >/dev/null || fail "Missing workflow tool: $tool"
done
work=$(mktemp -d)
original_ranges=""
network_changed=false
azd_session_started=false
cleanup() {
	local status=$?
	trap - EXIT
	if [[ "$network_changed" == true ]]; then
		if ! azure_refresh || ! az aks update --resource-group "$AZURE_RESOURCE_GROUP" --name "$cluster" \
			--api-server-authorized-ip-ranges "$original_ranges" --only-show-errors --output none; then
			printf 'ERROR: API CIDR restoration failed; remove the temporary CI /32 explicitly before reuse.\n' >&2
			status=1
		fi
	fi
	if [[ "$azd_session_started" == true ]] && ! azd auth logout --no-prompt; then
		printf 'ERROR: Azure Developer CLI credential cleanup failed.\n' >&2
		status=1
	fi
	rm -f -- "$work/kubeconfig" "$work/kubeconfig.lock" "$work/api-error"
	rmdir -- "$work"
	exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export KUBECONFIG="$work/kubeconfig"
# Unlike a fixed OIDC assertion, azd's native GitHub credential provider renews
# tokens throughout long Flux readiness and graceful teardown waits.
azd_session_started=true
azd auth login --client-id "$AZURE_CLIENT_ID" --tenant-id "$AZURE_TENANT_ID" \
	--federated-credential-provider github --no-prompt
ranges=$(az aks show --resource-group "$AZURE_RESOURCE_GROUP" --name "$cluster" \
	--query apiServerAccessProfile.authorizedIpRanges -o json)
jq -e 'type=="array" and length>0 and length<199 and all(.[];type=="string")' <<<"$ranges" >/dev/null ||
	fail 'Refusing to operate on an API without an explicit existing CIDR allowlist'
original_ranges=$(jq -r 'join(",")' <<<"$ranges")
ip=$(curl -4fsS --proto '=https' --max-time 20 https://api.ipify.org)
jq -ne --arg ip "$ip" '$ip|test("^([0-9]{1,3}\\.){3}[0-9]{1,3}$") and
  (split(".")|all(.[];tonumber>=0 and tonumber<=255))' >/dev/null ||
	fail 'Public IPv4 discovery returned an invalid address'
temporary_ranges=$(jq -r --arg cidr "$ip/32" '.+[$cidr]|unique|join(",")' <<<"$ranges")
# Set cleanup responsibility BEFORE the ARM call: an interrupted/failed client
# request can still have changed server-side configuration.
network_changed=true
az aks update --resource-group "$AZURE_RESOURCE_GROUP" --name "$cluster" \
	--api-server-authorized-ip-ranges "$temporary_ranges" --only-show-errors --output none
az aks get-credentials --resource-group "$AZURE_RESOURCE_GROUP" --name "$cluster" \
	--file "$KUBECONFIG" --format exec --overwrite-existing --only-show-errors
kubelogin convert-kubeconfig --login azd --kubeconfig "$KUBECONFIG"
ready=false
for ((attempt = 0; attempt < 60; attempt++)); do
	if kubectl get --raw=/readyz --request-timeout=10s >/dev/null 2>"$work/api-error"; then
		ready=true
		break
	fi
	printf 'Waiting for the single-host allowlist and Entra RBAC to propagate.\n'
	sleep 10
done
if [[ "$ready" != true ]]; then
	cat "$work/api-error" >&2
	fail 'Kubernetes API did not become available with Entra credentials'
fi
cd -- "$root"
case "$action" in
deploy)
	reconciled=false
	for ((attempt = 0; attempt < 180; attempt++)); do
		kustomization=$(kubectl -n flux-system get kustomization flux-system-platform \
			-o json --request-timeout=30s)
		# Flux follows main, so wait until the revision it last fetched is applied and healthy.
		if jq -e '
          .status.observedGeneration==.metadata.generation and
          (.status.lastAppliedRevision // "") != "" and
          .status.lastAppliedRevision==.status.lastAttemptedRevision and
          any(.status.conditions[]?; .type=="Ready" and .status=="True")' \
			<<<"$kustomization" >/dev/null; then
			reconciled=true
			break
		fi
		if ((attempt % 6 == 0)); then
			printf 'Waiting for Flux to reconcile main (attempt %s/180).\n' "$((attempt + 1))"
			kubectl -n flux-system get helmreleases -o json --request-timeout=30s |
				jq -r '.items[] | .metadata.name as $name | .status.conditions[]? |
            select(.type=="Ready" and .status!="True") |
            "\($name): \(.reason): \(.message)"'
		fi
		sleep 10
	done
	if [[ "$reconciled" != true ]]; then
		kubectl -n flux-system get kustomizations,helmreleases -o wide >&2
		fail 'Flux did not report main ready; inspect reconciliation conditions'
	fi
	kubectl -n cache rollout status daemonset/cache-node-routing --timeout=10m
	for namespace in arc-system arc-benchmark-system; do
		kubectl -n "$namespace" rollout status deployment/arc-vault-secret-sync --timeout=10m
	done
	kubectl -n arc-runners wait --for=jsonpath='{.status.phase}'=Running \
		"autoscalingrunnerset/arc-workload-${SELECTED_ENVIRONMENT:?Missing selected environment}" --timeout=10m
	kubectl -n arc-benchmark-runners wait --for=jsonpath='{.status.phase}'=Running \
		"autoscalingrunnerset/arc-benchmark-$SELECTED_ENVIRONMENT" --timeout=10m
	printf 'Flux reconciled %s and both ARC scale sets are ready.\n' \
		"$(jq -r .status.lastAppliedRevision <<<"$kustomization")"
	;;
teardown)
	cluster_id=$(jq -er --arg name "$cluster" '.[] | select(.name==$name) | .id' <<<"$inventory")
	configurations=$(az rest --method get --url \
		"https://management.azure.com$cluster_id/providers/Microsoft.KubernetesConfiguration/fluxConfigurations?api-version=2025-04-01")
	if jq -e 'any(.value[]; .name=="flux-system")' <<<"$configurations" >/dev/null; then
		configuration_id="$cluster_id/providers/Microsoft.KubernetesConfiguration/fluxConfigurations/flux-system"
		az resource update --ids "$configuration_id" \
			--api-version 2025-04-01 --set properties.suspend=true --output none
		suspended=false
		for ((attempt = 0; attempt < 60; attempt++)); do
			state=$(az resource show --ids "$configuration_id" --api-version 2025-04-01 \
				--query properties.complianceState -o tsv)
			if [[ "$state" == Suspended ]]; then
				suspended=true
				break
			fi
			sleep 5
		done
		[[ "$suspended" == true ]] || fail 'Azure did not confirm suspended reconciliation before cleanup'
	fi
	# Suspend the in-cluster reconciliation immediately as well: Azure's agent
	# applies its suspend asynchronously. Existing release finalizers still run.
	kustomization_crd=$(kubectl get crd kustomizations.kustomize.toolkit.fluxcd.io --ignore-not-found -o name)
	if [[ -n "$kustomization_crd" ]]; then
		kubectl -n flux-system get kustomizations -o name |
			xargs -r -I '{}' kubectl -n flux-system patch '{}' --type merge -p '{"spec":{"suspend":true}}'
	fi
	helmrelease_crd=$(kubectl get crd helmreleases.helm.toolkit.fluxcd.io --ignore-not-found -o name)
	if [[ -n "$helmrelease_crd" ]]; then
		kubectl -n flux-system get helmreleases -o name |
			xargs -r -I '{}' kubectl -n flux-system patch '{}' --type merge -p '{"spec":{"suspend":true}}'
		for release in arc-benchmark arc-demo; do
			kubectl -n flux-system delete helmrelease "$release" --ignore-not-found --wait=true --timeout=10m
		done
	fi
	kubectl -n arc-benchmark delete jobs -l app.kubernetes.io/name=arc-cache-benchmark \
		--ignore-not-found --cascade=foreground --wait=true --timeout=120s
	kubectl -n cache delete daemonset/cache-node-routing \
		--ignore-not-found --cascade=foreground --wait=true --timeout=120s
	if [[ -n "$helmrelease_crd" ]]; then
		for release in benchmark-observability arc-benchmark-controller arc-controller \
			benchmark-arc-policy benchmark-runner benchmark-cache rootless-buildkit \
			trust-manager registry-cache foundation kube-prometheus-stack cert-manager; do
			kubectl -n flux-system delete helmrelease "$release" --ignore-not-found --wait=true --timeout=10m
		done
		remaining=$(kubectl -n flux-system get helmreleases -o name)
		[[ -z "$remaining" ]] || fail "Unexpected Flux releases remain; inspect before reuse: $remaining"
	fi
	;;
esac
