# Varco Configuration & API Reference (v1.0.0)

## Environment Variables

| Variable | Default | Description |
|---|---|---|
| `VARCO_HTTP_PORT` | `8080` | HTTP listener port |
| `VARCO_HTTPS_PORT` | `8443` | HTTPS listener port |
| `VARCO_ADMIN_PORT` | `9000` | Admin API, Dashboard & `/metrics` port |
| `VARCO_CONFIG` | `varco.yaml` | Static route configuration file path |
| `VARCO_ACCESS_LOG` | `true` | Enable/disable stdout access logging (`false`/`0` to disable) |
| `VARCO_ACCESS_LOG_FORMAT` | `text` | `text` or `json` structured access logs |
| `VARCO_SECURITY_HEADERS` | `false` | Globally inject `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`, and `Strict-Transport-Security` (HTTPS) |
| `VARCO_COMPRESS` | `false` | Globally enable streaming `gzip` response compression |
| `VARCO_TRUSTED_PROXIES` | *(unset)* | Comma-separated trusted proxy IPs/CIDRs (e.g. `10.0.0.0/8,127.0.0.1`); untrusted `X-Forwarded-*` headers are stripped |
| `VARCO_K8S_INGRESS_CLASS` | `varco` | Comma-separated IngressClass names watched by Kubernetes discovery |
| `VARCO_K8S_PUBLISH_STATUS_ADDRESS` | *(unset)* | Comma-separated IPs/hostnames synced to `Ingress.status.loadBalancer` |
| `VARCO_ADMIN_TOKEN` / `VARCO_ADMIN_USER` / `VARCO_ADMIN_PASSWORD` | *(unset)* | Admin API & Dashboard authentication |

## Kubernetes Ingress Annotations

| Annotation | Example | Description |
|---|---|---|
| `varco.io/strip-path` | `"true"` | Strip matched route prefix before forwarding |
| `varco.io/load-balancer` | `"random"` | Load balancing algorithm (`round_robin` or `random`) |
| `varco.io/upstream-scheme` | `"https"` | Upstream scheme (`http` or `https`, also `nginx.ingress.kubernetes.io/backend-protocol`) |
| `varco.io/upstream-protocol` | `"http2"` | Upstream protocol (`http1`, `http2`, `h2c`, `grpc`, `grpcs`) |
| `varco.io/upstream-tls-verify` | `"true"` | Verify upstream TLS certificates against CAStore |
| `varco.io/proxy-timeout` / `varco.io/timeout` | `"60000"` | Request timeout in ms (also `nginx.ingress.kubernetes.io/proxy-read-timeout` in seconds) |
| `varco.io/max-body-size` | `"50m"` | Max request body size (`k`/`m`/`g`, `"0"` = unlimited; also `nginx.ingress.kubernetes.io/proxy-body-size`) |
| `varco.io/security-headers` | `"true"` | Enable default security headers per route |
| `varco.io/compress` | `"true"` | Enable streaming `gzip` response compression per route |
| `varco.io/rate-limit` | `"100/60s"` | Per-IP fixed-window rate limit (`<requests>/<window>(ms\|s\|m\|h)`) |
| `varco.io/auth-url` | `"http://auth.svc/verify"` | ForwardAuth verification endpoint (also `nginx.ingress.kubernetes.io/auth-url`) |
| `varco.io/auth-response-headers` | `"x-auth-user,x-auth-email"` | Headers copied from ForwardAuth 2xx response to upstream |

## Kubernetes Gateway API

Varco watches `/apis/gateway.networking.k8s.io/v1/httproutes` (if installed) and translates `hostnames`, `rules[].matches` (`PathPrefix`, `Exact`), `backendRefs` (including weighted traffic splitting via `weight`), and `RequestHeaderModifier` / `ResponseHeaderModifier` filters.

## Admin & Observability Endpoints (Port `VARCO_ADMIN_PORT`)

- `GET /dashboard` — Real-time web dashboard
- `GET /metrics` — Prometheus exposition metrics (BEAM + HTTP counters, bytes, latency sums/counts)
- `GET /api/v1/ping` — Health/Readiness probe (`200 ok`, `503 draining` during graceful shutdown)
- `GET /api/v1/openapi.json` — OpenAPI 3.0.3 specification
- `GET /api/v1/routes`, `POST /api/v1/routes`, `DELETE /api/v1/routes/:id` — Route management
- `GET /api/v1/certificates` — Managed TLS certificates
- `GET /api/v1/cluster` — Cluster peers and status
