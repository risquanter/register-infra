# ADR-INFRA-007: SPA Serving Strategy — nginx Frontend Pod + Envoy Gateway Ingress

**Status:** Accepted (frontend chart at `infra/helm/frontend/`; §2 and §3 amended for Envoy Gateway, awaiting implementation — see ADR-INFRA-013 for the ingress datapath and ADR-INFRA-018 for edge enforcement. Hetzner needs only the ACME issuer swap.)  
**Date:** 2026-03-10  
**Tags:** frontend, spa, nginx, envoy-gateway, ingress, routing

---

## Context

- A browser navigating to `/w/{key}` (bookmark, refresh, shared link) sends `GET /w/{key}` with `Accept: text/html` — the server must return `index.html`; without server-side handling this is a 404
- The same `/w/{key}` path is a live API endpoint; the proxy must distinguish browser navigation from API calls using the `Accept` header (`text/html` → SPA shell, `application/json` → backend)
- An edge proxy routes between backends but cannot serve files from a filesystem; `try_files`-style fallback to `index.html` requires a file-serving component
- TLS termination and SPA file serving are separate concerns; separating them keeps each component replaceable independently
- `/w/*` paths use capability-URL authorization (ADR-021): the URL is the credential, no JWT is required; the edge's token requirement must exempt these paths

---

## Decision

### 1. nginx Pod as File Server and Accept-Header Router

An nginx `Deployment` in the `register` namespace serves static SPA assets and applies Accept-header discrimination for the `/w/*` path. All Accept-header routing lives in nginx config, not in Gateway API resources.

```nginx
# Key routing rule — dual-purpose /w/* path
location /w/ {
    # JSON API calls (Fetch/XHR from SPA JavaScript)
    if ($http_accept ~* "application/json") {
        proxy_pass http://register.register.svc.cluster.local:8090;
        break;
    }
    # Browser navigation → SPA shell
    try_files $uri /index.html;
}

# Static assets — longest-match wins over SPA fallback
location ~* \.(js|css|woff2|svg|png|ico)$ {
    root /srv/app;
    expires 1y;
    add_header Cache-Control "public, immutable";
}

# API endpoints — unconditionally proxied
location /workspaces { proxy_pass http://register.register.svc.cluster.local:8090; }
location /health     { proxy_pass http://register.register.svc.cluster.local:8090; }
location /docs       { proxy_pass http://register.register.svc.cluster.local:8090; }

# Default — SPA fallback
location / {
    root /srv/app;
    try_files $uri /index.html;
}
```

### 2. Envoy Gateway Terminates TLS; Routes Divide Paths, Not Content

An Envoy Gateway `Gateway` listens on port 443, terminates TLS using a cert-manager `Certificate`, and forwards to the nginx `Service`. Its `HTTPRoute`s match paths only, to attach the edge's token rules per class of path (ADR-INFRA-018 §1). Every route has the same backend, and no route matches a header.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: register-ingress
  namespace: register
spec:
  gatewayClassName: eg
  listeners:
    - name: https
      port: 443
      protocol: HTTPS
      tls:
        mode: Terminate
        certificateRefs:
          - name: register-ingress-tls   # cert-manager Certificate
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: register-authenticated
  namespace: register
spec:
  parentRefs:
    - name: register-ingress
  rules:
    - matches: [{ path: { type: PathPrefix, value: / } }]
      backendRefs:
        - name: frontend
          port: 8080
```

### 3. A Public Route for Capability URLs

`/w/*` paths use capability-URL authorization (ADR-021) — the URL is the credential, no JWT is required. They are served by the `register-public` route, whose `SecurityPolicy` sets `jwt.optional: true`: a request without a token passes, and a token that is present must be valid. Every path not matched by a public or denied route needs a valid token.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: register-public
  namespace: register
spec:
  parentRefs: [{ name: register-ingress }]
  rules:
    - matches:
        - path: { type: PathPrefix, value: /w/ }
        - path: { type: Exact, value: /workspaces }
        - path: { type: Exact, value: /health }
      backendRefs: [{ name: frontend, port: 8080 }]
```

### 4. Container Image Lives in the register Repo

The frontend image is a multi-stage build: Node build stage produces `index.html` and static assets; the runtime stage copies them into an nginx base image alongside a baked-in `nginx.conf`.

It belongs in the `risquanter/register` repo at `containers/prod/Dockerfile.frontend-prod`, following the established layout:

```
containers/
  builders/   Dockerfile.irmin-builder, Dockerfile.graalvm-builder
  dev/        Dockerfile.irmin-dev, Dockerfile.register-dev
  prod/       Dockerfile.irmin-prod, Dockerfile.register-prod
              Dockerfile.frontend-prod   ← new
```

`register-infra` does not build images. It only references them by tag in Helm values, identical to how it references the register-server and irmin images.

---

## Code Smells

### ❌ Accept-Header Routing in HTTPRoute

```yaml
# BAD: attempting Accept-header split at the edge proxy.
# HTTPRoute can match headers and route to backends, but it cannot serve
# files. There is no backend to route text/html requests to — index.html
# lives on disk, not in a Service.
rules:
  - matches:
      - headers:
          - name: Accept
            value: application/json
    backendRefs:
      - name: register
        port: 8090
  - backendRefs:
      - name: ??? # no file server exists here
```

```nginx
# GOOD: the entire routing decision is in nginx where a file system is available.
```

### ❌ TLS Termination in nginx, Bypassing the Gateway

```yaml
# BAD: mounting the cert-manager certificate directly into nginx.
# This bypasses TLS lifecycle management, duplicates certificate wiring,
# and removes the edge's token checks, which need the decrypted request.
volumes:
  - name: tls
    secret:
      secretName: register-tls
containers:
  - name: frontend
    volumeMounts:
      - name: tls
        mountPath: /etc/nginx/ssl
```

```yaml
# GOOD: the Envoy Gateway proxy terminates TLS; nginx receives the decrypted request.
# cert-manager renews the certificate; the Gateway picks up the rotation.
```

### ❌ nginx Config as Inline Values String

```yaml
# BAD: embedding nginx.conf as a raw string in Helm values.yaml.
# No syntax highlighting, no validation, no reuse across environments.
nginxConf: |
  server { location / { ... } }
```

```yaml
# GOOD: nginx.conf in a dedicated ConfigMap template with named fields
# or — preferably — baked into the container image (no runtime ConfigMap dependency).
```

---

## Implementation

| Location | Artifact |
|----------|---------|
| `risquanter/register` → `containers/prod/Dockerfile.frontend-prod` | Multi-stage image: Node build + nginx runtime + nginx.conf |
| `infra/helm/frontend/` | Helm chart: Deployment, Service, ServiceAccount, NetworkPolicy |
| `infra/argocd/apps/frontend.yaml` | ArgoCD Application for the frontend chart |
| `infra/k8s/gateway/` | `Gateway`, `HTTPRoute` and `SecurityPolicy` resources; `register-public` serves `/w/*` |
| `infra/secrets/` | cert-manager `ClusterIssuer` + `Certificate` for the domain |

---

## Alternatives Rejected

### CDN as Primary Serving Mechanism

- **What**: push built SPA assets (JS, CSS, HTML) to a CDN edge network (Cloudflare, CloudFront); use edge functions for Accept-header routing; point the CDN origin to the Hetzner node for API calls
- **Why rejected**: CDNs add value for geographic distribution and DDoS protection — neither is relevant at the current scale and user base. The architecture is equivalent (static file server + API proxy), just relocated to the edge; the switch is not architecturally disruptive and is identified as a potential improvement should geographic reach or traffic volume warrant it in the future. Starting with an nginx pod avoids premature dependency on a third-party network service while the application is not yet in production.

### Dedicated Ingress Controller (Traefik, nginx-ingress)

- **What**: install a full Ingress controller (Traefik or nginx-ingress) as the cluster entry point; use `Ingress` resources for routing
- **Why rejected**: Gateway API replaces the `Ingress` API for new deployments, and Envoy Gateway implements it. An `Ingress` controller adds a second L7 proxy beside the edge proxy and the frontend nginx pod, with no capability benefit. k3s Traefik is explicitly disabled in cluster config.

### nginx as a Second Container in the register Pod

- **What**: run nginx inside the register application pod to handle SPA fallback; no dedicated frontend pod
- **Why rejected**: it couples the SPA's release and scaling to the API server's, and a NetworkPolicy can no longer tell nginx from the API server, because both share the pod's address. A dedicated frontend `Deployment` keeps them separate.

---

## References

- ADR-021: Capability URLs — authorization model for `/w/*` paths (no JWT, URL is the credential)
- ADR-025 (register repo): SPA Routing Strategy — choice of path-based over hash-based routing and the resulting proxy requirement
- [ADR-INFRA-018](ADR-INFRA-018.md) — edge enforcement by Envoy Gateway
- [Envoy Gateway documentation](https://gateway.envoyproxy.io/docs/)
