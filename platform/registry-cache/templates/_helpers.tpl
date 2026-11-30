{{- define "registry-cache.namespace" -}}
{{- required "namespace is required" .Values.namespace -}}
{{- end -}}

{{- define "registry-cache.serverName" -}}
origin-meter.{{ include "registry-cache.namespace" . }}.svc
{{- end -}}
