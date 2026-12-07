{{- define "platform.portSuffix" -}}
{{- $port := int (.Values.ingressPort | default 8000) -}}
{{- if or (eq $port 80) (eq $port 443) -}}
{{- "" -}}
{{- else -}}
{{- printf ":%d" $port -}}
{{- end -}}
{{- end -}}

{{- define "platform.keycloakUrl" -}}
{{- printf "%s://%s%s" (.Values.scheme | default "http") .Values.hosts.keycloak (include "platform.portSuffix" .) -}}
{{- end -}}

{{- define "platform.argocdUrl" -}}
{{- printf "%s://%s%s" (.Values.scheme | default "http") .Values.hosts.argocd (include "platform.portSuffix" .) -}}
{{- end -}}

{{- define "platform.traefikUrl" -}}
{{- printf "%s://%s%s" (.Values.scheme | default "http") .Values.hosts.traefik (include "platform.portSuffix" .) -}}
{{- end -}}

{{- define "platform.prometheusUrl" -}}
{{- printf "%s://%s%s" (.Values.scheme | default "http") .Values.hosts.prometheus (include "platform.portSuffix" .) -}}
{{- end -}}

{{- define "platform.grafanaUrl" -}}
{{- printf "%s://%s%s" (.Values.scheme | default "http") .Values.hosts.grafana (include "platform.portSuffix" .) -}}
{{- end -}}

{{- define "platform.entryPoint" -}}
{{- if or (.Values.tls.enabled) (eq (.Values.scheme | default "http") "https") -}}
websecure
{{- else -}}
web
{{- end -}}
{{- end -}}

{{- define "platform.cookieSecure" -}}
{{- if eq (.Values.scheme | default "http") "https" -}}
true
{{- else -}}
false
{{- end -}}
{{- end -}}

{{- define "platform.sslRequired" -}}
{{- if eq (.Values.scheme | default "http") "https" -}}
external
{{- else -}}
none
{{- end -}}
{{- end -}}

{{- define "platform.labels" -}}
app.kubernetes.io/part-of: platform-sso
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
