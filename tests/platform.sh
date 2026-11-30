#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="tests/.platform-$$"
mkdir -m 700 "$work"
trap 'rm -rf -- "$work"' EXIT

kubectl kustomize platform/gitops >"$work/flux.yaml"
STRING_QUOTE='"' CACHE_MAX_BYTES=20000000000 CACHE_RETENTION_DAYS=30 CACHE_PVC_SIZE=32Gi \
	envsubst "\${STRING_QUOTE} \${CACHE_MAX_BYTES} \${CACHE_RETENTION_DAYS} \${CACHE_PVC_SIZE}" \
	<"$work/flux.yaml" >"$work/substituted.yaml"
kubectl patch --local --type merge -f "$work/substituted.yaml" -p '{}' -o json |
	jq -es '
    [.[] | select(.kind == "HelmRelease" and
      (.metadata.name == "registry-cache" or .metadata.name == "benchmark-cache"))] |
    length == 2 and all(.[]; .spec.values.nginx.maxSize == "20000000000")' >/dev/null
kubectl patch --local --type merge -f "$work/substituted.yaml" -p '{}' -o json |
	jq -s '.[] | select(.kind == "HelmRelease" and .metadata.name == "registry-cache") |
    .spec.values' >"$work/cache-values.json"
helm template registry-cache platform/registry-cache -n platform-system \
	--set-file meterCode=platform/benchmark/meter.js \
	-f "$work/cache-values.json" >/dev/null
helm package platform --destination "$work" >/dev/null
tar -xOf "$work/runner-cache-platform-0.1.0.tgz" runner-cache-platform/benchmark/meter.js |
	cmp - platform/benchmark/meter.js
if tar -tzf "$work/runner-cache-platform-0.1.0.tgz" |
	grep -Eq '^runner-cache-platform/(gitops|registry-cache|buildkit|benchmark-arc|observability)/'; then
	echo 'Foundation package unexpectedly includes another chart or GitOps manifests' >&2
	exit 1
fi
helm template foundation "$work/runner-cache-platform-0.1.0.tgz" -n platform-system \
	--set arc.identityClientId=identity --set arc.keyVaultName=vault \
	--set arc.tenantId=tenant --set arc.certificateVersion=version >"$work/foundation.yaml"
helm template registry-cache platform/registry-cache -n platform-system \
	--set-file meterCode=platform/benchmark/meter.js >"$work/cache.yaml"
helm template benchmark-cache platform/registry-cache -n platform-system \
	--set-file meterCode=platform/benchmark/meter.js --set namespace=arc-benchmark \
	--set createNamespace=true --set benchmark.enabled=true --set nginx.clusterIP= \
	--set meter.originIP= --set meter.peerIP= >"$work/benchmark-cache.yaml"
helm template benchmark-observability platform/observability -n monitoring >"$work/monitoring.yaml"
helm template benchmark-arc-policy platform/benchmark-arc -n arc-benchmark-runners >"$work/benchmark-policy.yaml"
helm template rootless-buildkit platform/buildkit -n platform-system >"$work/buildkit.yaml"
helm template benchmark platform/benchmark -n arc-benchmark \
	--show-only templates/networkpolicy.yaml >"$work/receiver-policy.yaml"

network_policy() {
	awk -v policy_namespace="$2" -v name="$3" 'BEGIN {RS="---"}
    /kind: NetworkPolicy/ && (policy_namespace == "" || $0 ~ ("namespace: " policy_namespace "([[:space:]]|,|}|$)")) &&
    $0 ~ ("name: " name "([[:space:]]|,|}|$)") {print}' "$1" |
		kubectl patch --local --type merge -f - -p '{}' -o json
}
network_policy "$work/foundation.yaml" arc-runners arc-allow-all-egress |
	jq -e '.spec.podSelector == {} and .spec.policyTypes == ["Egress"] and .spec.egress == [{}]' >/dev/null
network_policy "$work/foundation.yaml" arc-runners arc-default-deny |
	jq -e '(.spec.policyTypes | index("Ingress")) != null and (.spec.ingress // []) == []' >/dev/null
network_policy "$work/buildkit.yaml" arc-buildkit buildkit |
	jq -e '.spec.egress == [{}] and (.spec.ingress // []) == [] and
    (.spec.policyTypes | index("Ingress")) != null' >/dev/null
network_policy "$work/foundation.yaml" arc-system arc-allow-required-egress |
	jq -e 'all(.spec.egress[]; has("ports") and (.ports | length > 0))' >/dev/null
network_policy "$work/benchmark-policy.yaml" arc-benchmark-runners benchmark-trigger-runner |
	jq -e 'all(.spec.egress[]; has("ports") and (.ports | length > 0))' >/dev/null
network_policy "$work/receiver-policy.yaml" "" arc-cache-benchmark-receiver |
	jq -e 'all(.spec.egress[].to[]; has("ipBlock") | not) and
    ([.spec.egress[].ports[].port] | sort | unique) == [53,8443]' >/dev/null
kubectl patch --local --type merge -f "$work/foundation.yaml" -p '{}' -o json |
	jq -es 'any(.[]; .kind=="CiliumClusterwideNetworkPolicy" and
    .metadata.name=="arc-demo-local-dns" and
    (.spec.endpointSelector.matchExpressions[0].values | sort) ==
      (["cache","arc-benchmark","arc-system","arc-benchmark-system","arc-runners",
        "arc-benchmark-runners","arc-buildkit"] | sort) and
    .spec.enableDefaultDeny.egress==false and
    any(.spec.egress[]; .toEntities == ["host"]) and
    any(.spec.egress[]; .toCIDR == ["169.254.10.11/32"]) and
    all(.spec.egress[].toPorts[].ports[]; .port=="53" and
      (.protocol=="TCP" or .protocol=="UDP")))' >/dev/null
kubectl patch --local --type merge -f "$work/foundation.yaml" -p '{}' -o json |
	jq -es 'any(.[]; .kind=="CiliumClusterwideNetworkPolicy" and
    .metadata.name=="arc-demo-node-cache" and
    .spec.endpointSelector.matchLabels ==
      {"k8s:io.kubernetes.pod.namespace":"cache","k8s:app":"registry-cache"} and
    .spec.ingress == [{fromEntities:["host","remote-node"],
      toPorts:[{ports:[{port:"8443",protocol:"TCP"}]}]}])' >/dev/null
kubectl patch --local --type merge -f "$work/foundation.yaml" -p '{}' -o json |
	jq -es 'any(.[]; .kind=="DaemonSet" and .metadata.name=="cache-node-routing" and
    any(.spec.template.spec.volumes[]; .name=="hosts" and .hostPath.type=="DirectoryOrCreate"))' >/dev/null

awk '/^    meterCode: \|/{capture=1;next} capture && /^      / {sub(/^      /, ""); print; next} capture {exit}' \
	"$work/foundation.yaml" | sed '$d' | cmp - platform/benchmark/meter.js
awk '/^  node-installer.sh: \|/{capture=1;next} capture && /^    / {sub(/^    /, ""); print; next} capture {exit}' \
	"$work/foundation.yaml" | sed '$d' | cmp - platform/cache/node-installer.sh
grep -q 'name: registry-meter-values' "$work/foundation.yaml"
grep -q 'reconcile.fluxcd.io/watch: Enabled' "$work/foundation.yaml"
grep -q 'meterCode: |' "$work/foundation.yaml"
grep -q 'name: arc-benchmark-system' "$work/foundation.yaml"
grep -q 'name: arc-benchmark-runners' "$work/foundation.yaml"
grep -q 'namespace: arc-benchmark-system' "$work/foundation.yaml"
test "$(grep -c 'name: arc-vault-secret-sync' "$work/foundation.yaml")" -ge 4
grep -q 'arc.github-runner-demo/api-client: "true"' "$work/foundation.yaml"
grep -q 'name: arc-api-access' "$work/foundation.yaml"
grep -q 'name: cache-routing-cleanup' "$work/cache.yaml"
grep -q 'helm.sh/hook: pre-delete' "$work/cache.yaml"
if grep -q 'name: METER_TOKEN_REALM' "$work/cache.yaml"; then
	echo 'Production meter must not override the token realm' >&2
	exit 1
fi
test "$(grep -c 'name: METER_TOKEN_REALM' "$work/benchmark-cache.yaml")" -eq 1
awk 'BEGIN {RS="---"} /kind: Deployment/ && /metadata: \{name: origin-meter, namespace: arc-benchmark\}/ {print}' \
	"$work/benchmark-cache.yaml" | grep -q 'name: METER_TOKEN_REALM'
grep -q 'value: "https://origin-meter.arc-benchmark.svc/token"' "$work/benchmark-cache.yaml"
if grep -q 'name: cache-routing-cleanup' "$work/benchmark-cache.yaml"; then
	echo 'Benchmark cache must not remove production node routing' >&2
	exit 1
fi
grep -q 'pod-security.kubernetes.io/enforce: privileged' "$work/benchmark-cache.yaml"
grep -q 'pod-security.kubernetes.io/audit: restricted' "$work/benchmark-cache.yaml"
grep -q 'pod-security.kubernetes.io/warn: restricted' "$work/benchmark-cache.yaml"
grep -q 'release: kube-prometheus-stack' "$work/monitoring.yaml"
grep -q 'app.kubernetes.io/name: arc-cache-benchmark' "$work/monitoring.yaml"
grep -q 'arc_cache_benchmark_upstream_layer_bytes' "$work/monitoring.yaml"
awk '/^  arc-cache-benchmark.json: \|/{capture=1;next} capture && /^    / {sub(/^    /, ""); print; next} capture {exit}' \
	"$work/monitoring.yaml" | node -e '
    let json = "";
    process.stdin.on("data", chunk => json += chunk);
    process.stdin.on("end", () => {
      const dashboard = JSON.parse(json);
      const result = dashboard.panels.find(panel => panel.id === 3);
      const expr = result.targets[0].expr;
      const mappings = result.fieldConfig.defaults.mappings[0].options;
      if (!expr.includes("completed_timestamp_seconds > 0") || !expr.includes("in_progress == 0") ||
          mappings["0"].color !== "red" || mappings["1"].color !== "green" ||
          !dashboard.panels.some(panel => panel.targets.some(target => target.expr.startsWith("up{")))) {
        process.exit(1);
      }
    });'
grep -q 'benchmark.github-runner-demo/trigger: "true"' "$work/benchmark-policy.yaml"
grep -q 'app.kubernetes.io/name: arc-cache-benchmark-results' "$work/benchmark-policy.yaml"
grep -q 'name: arc-benchmark-public-ca' "$work/benchmark-policy.yaml"
grep -q 'resourceNames: \[cache-server-ca\]' "$work/benchmark-policy.yaml"
grep -q 'port: 6443' "$work/benchmark-policy.yaml"
grep -q 'add: \[SETUID, SETGID\]' "$work/buildkit.yaml"
grep -q 'BUILDKIT_HOST' "$work/foundation.yaml"
grep -q 'kind: OCIRepository' "$work/flux.yaml"
grep -q 'name: flux-system' "$work/flux.yaml"
# Flux follows main; the benchmark reads the applied revision instead of a deploy-time commit.
if grep -q 'DEPLOYMENT_COMMIT' "$work/flux.yaml"; then exit 1; fi
helm template benchmark platform/benchmark -n arc-benchmark \
	--show-only templates/rbac.yaml >"$work/benchmark-rbac.yaml"
grep -q 'resourceNames: \[flux-system-platform\]' "$work/benchmark-rbac.yaml"
grep -q 'serviceAccountName: benchmark-trigger' "$work/flux.yaml"
grep -q 'audience: arc-cache-benchmark' "$work/flux.yaml"
grep -q 'watchSingleNamespace: arc-benchmark-runners' "$work/flux.yaml"
for scale_set in ARC_WORKLOAD_SCALE_SET ARC_BENCHMARK_SCALE_SET; do
	grep -q "runnerScaleSetName:.*\\\${$scale_set}" "$work/flux.yaml"
done
kubectl patch --local --type merge -f "$work/flux.yaml" -p '{}' -o json |
	jq -es '
    [.[] | select(.kind == "HelmRelease")] as $releases |
    [$releases[] | select(.metadata.name == "kube-prometheus-stack")] as $monitoring |
    [$releases[] | select(.metadata.name == "arc-controller")] as $controllers |
    ($monitoring | length) == 1 and
    $monitoring[0].spec.values.grafana.deploymentStrategy.type == "Recreate" and
    ($controllers | length) == 1 and
    ($controllers[0].spec.dependsOn | map(.name) | index("registry-cache")) != null' >/dev/null
# Overriding ARC's runner container drops the chart default; the image itself only runs /bin/bash.
kubectl patch --local --type merge -f "$work/flux.yaml" -p '{}' -o json |
	jq -es '
    [.[] | select(.kind == "HelmRelease" and .spec.values.runnerScaleSetName != null)] as $sets |
    ($sets | length) == 2 and
    all($sets[]; .spec.values.template.spec.containers |
      any(.[]; .name == "runner" and .command == ["/home/runner/run.sh"])) and
    all($sets[] | select(.spec.values.containerMode.type == "kubernetes");
      .spec.values.template.spec.securityContext.fsGroup == 123)' >/dev/null
echo 'PASS: Flux packaging, routing teardown, monitoring and BuildKit contracts'
