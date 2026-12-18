{{/* Chart name. */}}
{{- define "tempro.name" -}}
{{- .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* Fully qualified release name. */}}
{{- define "tempro.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{/*
Name of the resources of one role: "<fullname>-<role>", with the fullname
truncated so the result never exceeds the 63-character DNS label limit.
Call with (dict "ctx" $ "role" "api").
*/}}
{{- define "tempro.componentName" -}}
{{- $suffix := printf "-%s" .role -}}
{{- $prefix := include "tempro.fullname" .ctx | trunc (int (sub 63 (len $suffix))) | trimSuffix "-" -}}
{{- printf "%s%s" $prefix $suffix -}}
{{- end -}}

{{/* Whether a role has autoscaling enabled (the map is optional). */}}
{{- define "tempro.autoscalingEnabled" -}}
{{- if dig "autoscaling" "enabled" false .cfg -}}true{{- end -}}
{{- end -}}

{{/*
Minimum number of replicas a role runs with: minReplicas with autoscaling,
otherwise replicas (default 1).
*/}}
{{- define "tempro.minReplicas" -}}
{{- if include "tempro.autoscalingEnabled" . -}}
{{- dig "autoscaling" "minReplicas" 1 .cfg -}}
{{- else if hasKey .cfg "replicas" -}}
{{- .cfg.replicas -}}
{{- else -}}
1
{{- end -}}
{{- end -}}

{{/*
Maximum number of replicas with autoscaling: maxReplicas when set, otherwise
(absent or null) twice the minimum from tempro.minReplicas. An explicit value
below the minimum fails the render instead of producing an invalid HPA.
Call with (dict "cfg" $cfg "role" $role).
*/}}
{{- define "tempro.maxReplicas" -}}
{{- $min := int (include "tempro.minReplicas" .) -}}
{{- $autoscaling := .cfg.autoscaling | default dict -}}
{{- if or (not (hasKey $autoscaling "maxReplicas")) (kindIs "invalid" $autoscaling.maxReplicas) -}}
{{- mul $min 2 -}}
{{- else if lt (int $autoscaling.maxReplicas) $min -}}
{{- fail (printf "roles.%s.autoscaling.maxReplicas (%d) must be >= minReplicas (%d)" (.role | default "<role>") (int $autoscaling.maxReplicas) $min) -}}
{{- else -}}
{{- int $autoscaling.maxReplicas -}}
{{- end -}}
{{- end -}}

{{/* Common labels. */}}
{{- define "tempro.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/name: {{ include "tempro.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: tempro
{{- end -}}

{{/* Selector labels for one role. Call with (dict "ctx" $ "role" "api"). */}}
{{- define "tempro.selectorLabels" -}}
app.kubernetes.io/name: {{ include "tempro.name" .ctx }}
app.kubernetes.io/instance: {{ .ctx.Release.Name }}
app.kubernetes.io/component: {{ .role }}
{{- end -}}

{{/* Container image reference, digest wins over tag. */}}
{{- define "tempro.image" -}}
{{- if .Values.image.digest -}}
{{ .Values.image.repository }}@{{ .Values.image.digest }}
{{- else -}}
{{ .Values.image.repository }}:{{ .Values.image.tag | default .Chart.AppVersion }}
{{- end -}}
{{- end -}}

{{/* Service account name. */}}
{{- define "tempro.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "tempro.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/* Restricted pod security context shared by every pod. */}}
{{- define "tempro.podSecurityContext" -}}
runAsNonRoot: true
runAsUser: 65532
runAsGroup: 65532
fsGroup: 65532
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/* Restricted container security context. */}}
{{- define "tempro.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: ["ALL"]
{{- end -}}

{{/* Environment shared by every container. */}}
{{- define "tempro.env" -}}
- name: TEMPRO_DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ .Values.database.existingSecret }}
      key: {{ .Values.database.urlKey }}
- name: TEMPRO_LISTEN
  value: {{ printf "0.0.0.0:%v" .Values.containerPort | quote }}
{{- range $name, $value := .Values.env }}
- name: {{ $name }}
  value: {{ $value | quote }}
{{- end }}
{{- end -}}
