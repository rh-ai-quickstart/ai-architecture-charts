{{/*
Expand the name of the chart.
*/}}
{{- define "ai-gateway.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
*/}}
{{- define "ai-gateway.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "ai-gateway.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "ai-gateway.labels" -}}
helm.sh/chart: {{ include "ai-gateway.chart" . }}
{{ include "ai-gateway.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.image.tag | trunc 63 | trimSuffix "-" | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/component: ai-gateway
{{- end }}

{{- define "ai-gateway.selectorLabels" -}}
app.kubernetes.io/name: {{ include "ai-gateway.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "ai-gateway.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "ai-gateway.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Name of the ConfigMap holding praxis.yaml
*/}}
{{- define "ai-gateway.configMapName" -}}
{{- default (include "ai-gateway.fullname" .) .Values.existingConfigMap }}
{{- end }}

{{/*
Host part of the backend endpoint (host:port)
*/}}
{{- define "ai-gateway.backendHost" -}}
{{- $parts := splitList ":" .Values.gateway.backend.endpoint }}
{{- if gt (len $parts) 1 }}
{{- initial $parts | join ":" }}
{{- else }}
{{- .Values.gateway.backend.endpoint }}
{{- end }}
{{- end }}

{{/*
True when a backend API key is configured
*/}}
{{- define "ai-gateway.backendApiKeyEnabled" -}}
{{- if or .Values.gateway.backend.apiKey.value .Values.gateway.backend.apiKey.existingSecret }}true{{- end }}
{{- end }}

{{- define "ai-gateway.backendApiKeySecretName" -}}
{{- default (printf "%s-backend" (include "ai-gateway.fullname" .)) .Values.gateway.backend.apiKey.existingSecret }}
{{- end }}

{{- define "ai-gateway.backendApiKeySecretKey" -}}
{{- if .Values.gateway.backend.apiKey.existingSecret }}{{ .Values.gateway.backend.apiKey.existingSecretKey }}{{ else }}api-key{{ end }}
{{- end }}

{{- define "ai-gateway.authSecretName" -}}
{{- default (printf "%s-auth" (include "ai-gateway.fullname" .)) .Values.gateway.auth.existingSecret }}
{{- end }}

{{- define "ai-gateway.authSecretKey" -}}
{{- if .Values.gateway.auth.existingSecret }}{{ .Values.gateway.auth.existingSecretKey }}{{ else }}password{{ end }}
{{- end }}

{{/*
Generated Praxis AI configuration (used when neither config nor
existingConfigMap is set).
*/}}
{{- define "ai-gateway.generatedConfig" -}}
{{- $gw := .Values.gateway -}}
{{- $backendHost := include "ai-gateway.backendHost" . -}}
listeners:
  - name: ai-gateway
    address: "0.0.0.0:{{ $gw.listenPort }}"
    filter_chains: [ai-gateway]

filter_chains:
  - name: ai-gateway
    filters:
      {{- if $gw.auth.enabled }}
      # Authenticate clients to the gateway and strip the gateway credential
      - filter: basic_auth
        realm: "ai-gateway"
        strip_authorization: true
        credentials:
          - username: {{ $gw.auth.username | quote }}
            env_var: GATEWAY_AUTH_PASSWORD
      {{- end }}
      {{- if $gw.anthropicTranslation.enabled }}

      # Validate Anthropic create-message bodies. Keyed by operation, so OpenAI
      # requests and bodyless probes such as GET /v1/models pass untouched.
      - filter: anthropic_messages_request
        on_invalid: reject

      # Anthropic Messages -> Chat Completions (and the non-streaming response back)
      - filter: anthropic_messages_to_chat_completions
        max_body_bytes: {{ int64 $gw.anthropicTranslation.maxBodyBytes }}
        {{- with $gw.anthropicTranslation.allowLossyFeatures }}
        allow_lossy_features:
          {{- toYaml . | nindent 10 }}
        {{- end }}
        conditions:
          - when:
              path: "/v1/messages"

      # Streaming Chat Completions SSE -> Anthropic SSE
      - filter: anthropic_messages_to_chat_completions_stream
        max_partial_event_bytes: 10485760
        max_tool_blocks: 10000
        response_conditions:
          - when:
              headers:
                content-type: "text/event-stream"

      # Never forward a caller's Anthropic key to the backend
      - filter: headers
        request_remove:
          - x-api-key

      - filter: path_rewrite
        replace:
          pattern: "^/v1/messages$"
          replacement: "/v1/chat/completions"
        conditions:
          - when:
              path_prefix: "/v1/messages"
      {{- end }}

      - filter: router
        routes:
          - path_prefix: "/"
            cluster: backend
      {{- if include "ai-gateway.backendApiKeyEnabled" . }}

      - filter: credential_injection
        clusters:
          - name: backend
            header: Authorization
            env_var: BACKEND_API_KEY
            header_prefix: "Bearer "
      {{- end }}

      - filter: load_balancer
        clusters:
          - name: backend
            {{- if $gw.backend.trustedPrivateEndpoints }}
            trusted_private_endpoints:
              {{- toYaml $gw.backend.trustedPrivateEndpoints | nindent 14 }}
            {{- else }}
            trusted_private_endpoints: [{{ $backendHost | quote }}]
            {{- end }}
            endpoints:
              - {{ $gw.backend.endpoint | quote }}
            {{- if $gw.backend.tls.enabled }}
            tls:
              sni: {{ default $backendHost $gw.backend.tls.sni | quote }}
            {{- end }}

admin:
  metrics_address: "127.0.0.1:{{ $gw.adminPort }}"

shutdown_timeout_secs: {{ $gw.shutdownTimeoutSecs }}
{{- end }}
