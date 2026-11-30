#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
context=kind-arc-hook-check
if [[ $(kubectl config current-context) != kind-arc-hook-check ]]; then
	echo 'This test requires the dedicated kind-arc-hook-check context' >&2
	exit 1
fi
work="tests/.arc-hook-admission-$$"
mkdir -m 700 "$work"
trap 'rm -rf -- "$work"' EXIT

for namespace in arc-system arc-runners; do
	kubectl --context "$context" create namespace "$namespace" --dry-run=client -o yaml |
		kubectl --context "$context" apply -f - >/dev/null
done
kubectl --context "$context" label namespace arc-runners --overwrite arc.github-runner-demo/isolated=true \
	pod-security.kubernetes.io/enforce=baseline >/dev/null
for serviceaccount in fixture-kube-mode arc-buildkit-client; do
	kubectl --context "$context" -n arc-runners create serviceaccount "$serviceaccount" --dry-run=client -o yaml |
		kubectl --context "$context" apply -f - >/dev/null
done
kubectl --context "$context" -n arc-runners create role fixture-kube-mode --verb=create --resource=pods,jobs --dry-run=client -o yaml |
	kubectl --context "$context" apply -f - >/dev/null
kubectl --context "$context" -n arc-runners create rolebinding fixture-kube-mode --role=fixture-kube-mode \
	--serviceaccount=arc-runners:fixture-kube-mode --dry-run=client -o yaml |
	kubectl --context "$context" apply -f - >/dev/null
kubectl --context "$context" apply -f platform/arc/security.yaml >/dev/null

awk '
  BEGIN { print "apiVersion: v1\nkind: Pod" }
  /^  pod-template.yaml: \|/ { capture=1; next }
  capture && /^    / {
    sub(/^    /, "")
    if ($0 == "metadata:") {
      print
      print "  name: hook-admission-check"
      print "  namespace: arc-runners"
    } else if ($0 == "    - name: \"$job\"") {
      print "    - name: job"
      print "      image: ghcr.io/actions/actions-runner:2.338.2@sha256:6d0b2d80d80f143f77dcb676e50920100bbb547e39e883454d57f45ab8c31300"
    } else print
    next
  }
  capture { exit }
' platform/arc/hook-template.yaml >"$work/pod.yaml"

actor=system:serviceaccount:arc-runners:fixture-kube-mode
kubectl --context "$context" create --dry-run=client -f "$work/pod.yaml" -o json |
	jq '.spec.volumes += [{"name":"work","persistentVolumeClaim":{"claimName":"runner-work"}}] |
      .spec.containers[0].volumeMounts += [{"name":"work","mountPath":"/__w"}]' >"$work/input.json"
kubectl --context "$context" create --as="$actor" --dry-run=server -f "$work/input.json" -o json >"$work/pod.json"
jq -e '.spec.serviceAccountName == "arc-buildkit-client" and
       .spec.automountServiceAccountToken == true and
       .metadata.labels["arc.github-runner-demo/api-client"] == "true" and
       any(.spec.volumes[]; .configMap.name? == "arc-buildkit-client-config") and
       any(.spec.volumes[]; any(.projected.sources[]?; has("serviceAccountToken"))) and
       any(.spec.containers[0].volumeMounts[]; .name == "arc-buildkit-client-config" and .readOnly == true) and
       any(.spec.containers[0].env[]; .name == "KUBECONFIG" and .value == "/etc/arc-buildkit/kubeconfig") and
       any(.spec.containers[0].env[]; .name == "BUILDKIT_HOST" and
         .value == "kube-pod://buildkit-0?context=buildkit&namespace=arc-buildkit&container=buildkitd")' \
	"$work/pod.json" >/dev/null
jq '{
  apiVersion:"batch/v1", kind:"Job",
  metadata:{name:"hook-admission-check", namespace:"arc-runners"},
  spec:{template:{metadata:{labels:.metadata.labels}, spec:(.spec | .restartPolicy="Never")}}
}' "$work/pod.json" >"$work/job.json"
kubectl --context "$context" create --as="$actor" --dry-run=server -f "$work/job.json" >/dev/null

reject() {
	local fixture=$1 expected=$2
	if kubectl --context "$context" create --as="$actor" --dry-run=server -f "$fixture" >"$work/rejection" 2>&1; then
		echo "Unexpected admission of $fixture" >&2
		exit 1
	fi
	grep -q "$expected" "$work/rejection"
}
jq '.spec.volumes += [{"name":"forbidden","secret":{"secretName":"arc-github-app"}}]' "$work/pod.json" >"$work/secret.json"
reject "$work/secret.json" 'arc-runner-pod-guard'
jq '.spec.volumes += [{"name":"forbidden","hostPath":{"path":"/etc"}}]' "$work/pod.json" >"$work/hostpath.json"
reject "$work/hostpath.json" 'hostPath'
jq '.spec.template.spec.containers[0].securityContext.privileged=true' "$work/job.json" >"$work/privileged-job.json"
reject "$work/privileged-job.json" 'arc-runner-job-guard'
jq '.spec.template.spec.serviceAccountName="arc-app-secret-sync"' "$work/job.json" >"$work/secret-sync-job.json"
reject "$work/secret-sync-job.json" 'arc-runner-job-guard'
echo 'PASS: ARC hook Pod and Job admitted; forbidden secret, hostPath and privileged Job denied'
