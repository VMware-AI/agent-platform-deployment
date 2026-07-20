{{/* Standard labels applied to every resource. */}}
{{- define "agent-platform.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: agent-platform
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
{{- end -}}

{{/* Component-scoped labels (callers pass . as scope, .component as string). */}}
{{- define "agent-platform.componentLabels" -}}
{{ include "agent-platform.labels" . }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{/* Selector labels (matchLabels, no version/instance so old/new pods match). */}}
{{- define "agent-platform.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/* Component-scoped selector labels. */}}
{{- define "agent-platform.componentSelectorLabels" -}}
{{ include "agent-platform.selectorLabels" . }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}