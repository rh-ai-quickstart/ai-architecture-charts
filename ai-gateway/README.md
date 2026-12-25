# AI Gateway Helm Chart

This Helm chart deploys an AI gateway on OpenShift using [Praxis AI](https://github.com/praxis-proxy/ai), an AI gateway built on the [Praxis](https://github.com/praxis-proxy/praxis) proxy. It sits between AI clients and model backends. It handles provider-aware routing, protocol translation and policy, so clients keep their own API shape.

## Overview

The AI Gateway chart creates:
- A Deployment running the Praxis AI gateway
- A ConfigMap with the gateway configuration (`praxis.yaml`)
- A Service and an optional OpenShift Route
- Optional Secrets for the backend API key and the gateway Basic auth password
- A ServiceAccount

With the default values, the gateway fronts a vLLM model from the [LLM Service](../llm-service/README.md) chart and serves two APIs on one endpoint:

| Client API | Path | What the gateway does |
| --- | --- | --- |
| OpenAI Chat Completions, Completions, Models | `/v1/chat/completions`, `/v1/completions`, `/v1/models`, ... | Proxied to vLLM unchanged |
| Anthropic Messages | `POST /v1/messages` | Translated to Chat Completions and back, including streaming |

The Anthropic translation means clients such as Claude Code can use models served by vLLM.

```mermaid
graph LR
    OAI[OpenAI clients] --> GW[AI Gateway<br/>Praxis AI]
    ANT[Anthropic clients<br/>e.g. Claude Code] --> GW
    GW -->|Chat Completions| LLM[LLM Service<br/>vLLM InferenceService]
```

Praxis AI can do much more than the default configuration shows. Through a custom configuration it can route by model or MCP tool, translate to Azure OpenAI, AWS Bedrock and Vertex AI, enforce token rate limits, call guardrails, report metering, and store OpenAI Responses state. See [Custom Configuration](#custom-configuration).

> [!IMPORTANT]
> Praxis AI is alpha software. Its configuration format and behavior may change before `v1.0.0`. The image tag in `values.yaml` is pinned, so test before you change it.

## Prerequisites

- OpenShift cluster (or Kubernetes, with `route.enabled=false`)
- Helm 3.x
- A Chat Completions-compatible backend, such as a model deployed with the [LLM Service](../llm-service/README.md) chart

## Installation

### Basic Installation

Deploy a model with llm-service, then point the gateway at its `-vllm` Service:

```bash
helm install llm-service ./llm-service/helm \
  --set models.llama-3-2-3b-instruct.enabled=true

helm install ai-gateway ./ai-gateway/helm
```

The default backend is `llama-3-2-3b-instruct-vllm:80`. llm-service creates a `<model>-vllm` ClusterIP Service for each enabled model, which maps port 80 to vLLM's port 8080, in the same namespace.

> [!NOTE]
> Don't use `<model>-predictor:80`. In raw deployment mode KServe creates the predictor Service as headless (`clusterIP: None`), so the name resolves to the pod IP and port 80 is not mapped to 8080. The gateway then fails with `Upstream ConnectRefused`. If you want the predictor Service, use `<model>-predictor:8080`.

### Installation with a Different Model or Namespace

```bash
helm install ai-gateway ./ai-gateway/helm \
  --set gateway.backend.endpoint=llama-3-1-8b-instruct-vllm.models.svc.cluster.local:80
```

### Installation with a Backend API Key

Use this when vLLM runs with `--api-key`, or when the backend is a hosted, OpenAI-compatible API. The key is injected as `Authorization: Bearer <key>` on requests to the backend.

```bash
# From an existing Secret (recommended)
helm install ai-gateway ./ai-gateway/helm \
  --set gateway.backend.apiKey.existingSecret=vllm-api-key \
  --set gateway.backend.apiKey.existingSecretKey=api-key

# Hosted HTTPS backend
helm install ai-gateway ./ai-gateway/helm \
  --set gateway.backend.endpoint=api.example.com:443 \
  --set gateway.backend.tls.enabled=true \
  --set gateway.backend.apiKey.existingSecret=provider-api-key
```

### Installation with Gateway Authentication

Require HTTP Basic auth from clients. The gateway strips the client's credential before forwarding, so it never reaches the backend.

```bash
helm install ai-gateway ./ai-gateway/helm \
  --set gateway.auth.enabled=true \
  --set gateway.auth.password=changeme
```

## Configuration

### Key Configuration Options

| Parameter | Description | Default |
| --- | --- | --- |
| `image.repository` | Praxis AI image | `quay.io/redhat-et/praxis-ai` |
| `image.tag` | Image tag (pinned build) | `sha-a10b1bc…` |
| `replicaCount` | Number of gateway replicas | `1` |
| `service.port` | Service port | `8080` |
| `route.enabled` | Create an OpenShift Route | `true` |
| `route.host` | Route hostname (generated when empty) | `""` |
| `gateway.backend.endpoint` | Backend `host:port` | `llama-3-2-3b-instruct-vllm:80` |
| `gateway.backend.trustedPrivateEndpoints` | Hostnames allowed to resolve to private IPs | host of `endpoint` |
| `gateway.backend.tls.enabled` | Use TLS to the backend | `false` |
| `gateway.backend.apiKey.existingSecret` | Secret with the backend API key | `""` |
| `gateway.anthropicTranslation.enabled` | Translate Anthropic Messages to Chat Completions | `true` |
| `gateway.anthropicTranslation.allowLossyFeatures` | Anthropic features stripped instead of rejected | `[prompt_caching, extended_thinking]` |
| `gateway.auth.enabled` | Require Basic auth from clients | `false` |
| `config` | Full Praxis AI configuration (replaces the generated one) | `""` |
| `existingConfigMap` | Existing ConfigMap with a `praxis.yaml` key | `""` |
| `env` | Extra environment variables for the gateway | `[]` |

### Container Image

The default image, `quay.io/redhat-et/praxis-ai`, is the Red Hat ET build. It includes the experimental OpenAI Responses and Conversations features and the PostgreSQL response store. To use the upstream release image instead:

```yaml
image:
  repository: ghcr.io/praxis-proxy/ai
  tag: "0.15.1"   # or 0.15.1-experimental, 0.15.1-fips
```

Upstream tags may ship a newer configuration format than the default image. Check your configuration against the matching Praxis AI release.

### Private Backend Addresses

Praxis AI blocks upstream hostnames that resolve to private IPs by default, as SSRF protection. Cluster Service names always resolve to private IPs. The chart therefore adds the backend host to `trusted_private_endpoints` for you. If you override it, list every hostname the gateway connects to:

```yaml
gateway:
  backend:
    endpoint: "my-model-vllm.models.svc.cluster.local:80"
    trustedPrivateEndpoints:
      - my-model-vllm.models.svc.cluster.local
```

### Anthropic Translation

Claude Code always sends `cache_control` (prompt caching) and `thinking` (extended thinking) markers, and Chat Completions cannot represent either. With the default `allowLossyFeatures`, the gateway strips them and reports what it dropped through an `x-degraded-features` response header and a warning log. Remove an entry to reject those requests with a 400 instead.

`/v1/messages/count_tokens` has no Chat Completions equivalent, so it returns 404 from a vLLM backend. Claude Code handles this.

### Custom Configuration

For multiple backends, model-based routing, MCP, rate limits, guardrails or any other Praxis AI feature, provide your own configuration. Start from the [Praxis AI example configurations](https://github.com/praxis-proxy/ai/tree/main/examples/configs) and the [filter reference](https://github.com/praxis-proxy/ai/blob/main/docs/filters/README.md).

```yaml
config: |
  listeners:
    - name: ai
      address: "0.0.0.0:8080"   # must bind 0.0.0.0 to be reachable through the Service
      filter_chains: [main]

  filter_chains:
    - name: main
      filters:
        - filter: router
          routes:
            - path_prefix: "/v1"
              cluster: vllm
        - filter: load_balancer
          clusters:
            - name: vllm
              trusted_private_endpoints: ["llama-3-2-3b-instruct-vllm"]
              endpoints:
                - "llama-3-2-3b-instruct-vllm:80"

  admin:
    metrics_address: "127.0.0.1:9901"   # keep loopback; probes run inside the pod

env:
  - name: OPENAI_API_KEY
    valueFrom:
      secretKeyRef:
        name: openai
        key: api-key
```

The `config` value is passed through Helm's `tpl`, so you can reference release values such as `{{ .Release.Namespace }}`. Pass secrets in through `env` and refer to them with the `env_var` fields in the configuration. Do not write secrets inline.

Keep these rules when you write your own configuration:
- Bind the proxy listener to `0.0.0.0:<gateway.listenPort>` (default `8080`).
- Keep `admin.metrics_address` on `127.0.0.1:<gateway.adminPort>` (default `9901`). It serves `/healthy`, `/ready` and `/metrics`, and the liveness and readiness probes call `/healthy` on it from inside the container. Health endpoints are no longer served on `admin.address`, which is now only the `/api` admin API. A public admin bind requires `insecure_options.allow_public_admin`.
- The config directory `/etc/praxis` is read-only. `/var/lib/praxis` is writable (an `emptyDir`) for stores such as SQLite. Use PostgreSQL for state that must survive restarts.

## Usage

### Testing the Gateway

```bash
# Get the gateway URL
GATEWAY_URL=https://$(oc get route ai-gateway -o jsonpath='{.spec.host}')
# or without a Route
oc port-forward svc/ai-gateway 8080:8080 & GATEWAY_URL=http://127.0.0.1:8080

# OpenAI-compatible API (passthrough)
curl -k $GATEWAY_URL/v1/models

curl -k -X POST $GATEWAY_URL/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "meta-llama/Llama-3.2-3B-Instruct",
    "messages": [{"role": "user", "content": "Hello"}]
  }'

# Anthropic Messages API (translated)
curl -k -X POST $GATEWAY_URL/v1/messages \
  -H "Content-Type: application/json" \
  -H "anthropic-version: 2023-06-01" \
  -d '{
    "model": "meta-llama/Llama-3.2-3B-Instruct",
    "max_tokens": 256,
    "messages": [{"role": "user", "content": "Hello"}]
  }'
```

If `gateway.auth.enabled=true`, add `-u gateway:<password>` to each request.

> [!NOTE]
> The examples use `curl -k` because many OpenShift clusters serve Routes with a self-signed ingress certificate. Without `-k`, curl fails with `SSL certificate problem: self-signed certificate in certificate chain`. `-k` turns off certificate verification, so on shared or production clusters trust the ingress CA instead:
>
> ```bash
> oc extract secret/router-ca -n openshift-ingress-operator --keys=tls.crt --to=- > ingress-ca.crt  # needs cluster-admin
> curl --cacert ingress-ca.crt $GATEWAY_URL/v1/models
> ```
>
> `-k` is not needed with the port-forward URL (plain HTTP) or on clusters with a trusted certificate.

### Using Claude Code Through the Gateway

```bash
export ANTHROPIC_BASE_URL=$GATEWAY_URL
export ANTHROPIC_MODEL=meta-llama/Llama-3.2-3B-Instruct
export ANTHROPIC_API_KEY=unused   # stripped by the gateway
export NODE_EXTRA_CA_CERTS=$PWD/ingress-ca.crt   # only for a self-signed Route certificate (see above)
claude
```

Small models handle Claude Code's tool use poorly. Use a model with reliable tool calling, and serve it with llm-service's tool-calling arguments enabled.

## Monitoring and Troubleshooting

### Checking Gateway Health

```bash
oc get pods -l app.kubernetes.io/name=ai-gateway
oc logs -l app.kubernetes.io/name=ai-gateway -f

# Admin endpoints (loopback only, so run them inside the pod)
oc exec deploy/ai-gateway -- wget -qO- http://127.0.0.1:9901/healthy
oc exec deploy/ai-gateway -- wget -qO- http://127.0.0.1:9901/metrics
```

### Common Issues

1. **Pod in CrashLoopBackOff**
   - Run `oc logs` first. Praxis AI refuses to start on an invalid configuration and logs the reason.
   - A custom `config` must bind its listener to `0.0.0.0` and keep `admin.metrics_address` on loopback.

2. **`upstream hostname resolved to private/reserved IP address`**
   - Add the backend hostname to `gateway.backend.trustedPrivateEndpoints`, or to `trusted_private_endpoints` in a custom config.

3. **502/503 from the gateway**
   - Check that the backend is ready: `oc get inferenceservice`.
   - Check that `gateway.backend.endpoint` matches the `<model>-vllm` Service name and port: `oc get svc`.
   - `Upstream ConnectRefused` to a `10.128.x.x`-style pod IP usually means the endpoint points at the headless `<model>-predictor` Service on port 80. Use `<model>-vllm:80` instead.

4. **400 on `/v1/messages`**
   - The request uses an Anthropic feature that Chat Completions cannot represent. The response body names it. Add the feature to `allowLossyFeatures` if one is listed there, or remove it from the request.

5. **Streaming responses cut off through the Route**
   - Raise the `haproxy.router.openshift.io/timeout` annotation in `route.annotations`.

## Uninstallation

```bash
helm uninstall ai-gateway
```
