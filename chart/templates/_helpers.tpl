{{- define "ict.name" -}}{{ .Release.Name }}-tests{{- end -}}
{{- define "ict.labels" -}}
app.kubernetes.io/name: rancher-in-cluster-tests
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}
