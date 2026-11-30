{{- define "benchmark-arc.caSyncPod" }}
metadata:
  labels: {app.kubernetes.io/name: benchmark-ca-sync}
spec:
  serviceAccountName: benchmark-ca-sync
  automountServiceAccountToken: true
  restartPolicy: OnFailure
  nodeSelector: {kubernetes.azure.com/mode: system}
  tolerations: [{key: CriticalAddonsOnly, operator: Exists}]
  securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, fsGroup: 10001, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: sync-public-ca
      image: docker.io/alpine/k8s@sha256:f7dbea27672a55bc2b7dd17cdec2d7a03664a7abef9852cbb8be845d9e70c308
      command: [bash, -ec]
      args:
        - |
          cert=$(kubectl -n arc-benchmark get secret cache-server-ca -o jsonpath='{.data.tls\.crt}')
          test -n "$cert"
          pem=$(printf '%s' "$cert" | base64 -d)
          current=$(kubectl -n cache get configmap arc-benchmark-ca-source -o jsonpath='{.data.ca\.crt}')
          if [ "$pem" != "$current" ]; then
            escaped=$(printf '%s\n' "$pem" | awk '{printf "%s\\n", $0}')
            kubectl -n cache patch configmap arc-benchmark-ca-source --type merge -p "{\"data\":{\"ca.crt\":\"$escaped\"}}"
          fi
      env: [{name: HOME, value: /work}]
      volumeMounts: [{name: work, mountPath: /work}]
      resources:
        requests: {cpu: 20m, memory: 64Mi}
        limits: {cpu: 200m, memory: 128Mi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
  volumes:
    - name: work
      emptyDir: {}
{{- end }}
