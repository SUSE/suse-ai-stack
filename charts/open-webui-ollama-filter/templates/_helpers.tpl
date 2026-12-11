{{- define "owof.name" -}}
{{- .Release.Name | trunc 50 | trimSuffix "-" -}}
{{- end -}}

{{- define "owof.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{/* Fails rendering when the vendored Function does not match the pinned hash. */}}
{{- define "owof.source" -}}
{{- $content := .Files.Get "files/suse_ai_ollama.py" -}}
{{- $pinned := index .Chart.Annotations "suse.ai/function-sha256" -}}
{{- if ne (sha256sum $content) $pinned -}}
{{- fail (printf "files/suse_ai_ollama.py has SHA-256 %s, Chart.yaml pins %s" (sha256sum $content) $pinned) -}}
{{- end -}}
{{- $content -}}
{{- end -}}

{{- define "owof.settings" -}}
{{- $settings := dict
  "id" .Values.function.id
  "name" .Values.function.name
  "description" .Values.function.description
  "sha256" (index .Chart.Annotations "suse.ai/function-sha256")
  "active" .Values.function.active
  "global" .Values.function.global
  "valves" .Values.function.valves
  "removePipelineIds" .Values.removePipelineIds
  "timeoutSeconds" .Values.job.timeoutSeconds
  "restart" (dict "enabled" .Values.openWebUI.restartOnSourceUpdate "podSelector" .Values.openWebUI.podSelector "namespace" .Release.Namespace)
-}}
{{- toPrettyJson $settings -}}
{{- end -}}
