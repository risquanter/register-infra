# ADR-INFRA-007: SPA Serving Strategy — nginx Frontend Pod + Envoy Gateway Ingress

**Status:** Accepted (frontend chart at `infra/helm/frontend/`; §1, §2 and §3 amended for Envoy Gateway, awaiting implementation — see ADR-INFRA-013 for the ingress datapath and ADR-INFRA-018 for edge enforcement. Hetzner needs only the ACME issuer swap.)  
**Date:** 2026-03-10  
**Tags:** frontend, spa, nginx, envoy-gateway, ingress, routing

---

## Context

- A browser navigating to `/w/{key}` (bookmark, refresh, shared link) sends `GET /w/{key}` with `Accept: text/html` — the server must return `index.html`; without server-side handling this is a 404
- The same `/w/{key}` path is a live API endpoint; the proxy must distinguish browser navigation from API calls using the `Accept` header (`text/html` → SPA shell, `application/json` → backend)
- An edge proxy routes between backends but cannot serve files from a filesystem; `try_files`-style fallback to `index.html` requires a file-serving component
- TLS termination and SPA file serving are separate concerns; separating them keeps each component replaceable independently
- `/w/*` paths use capability-URL authorization (ADR-021): the URL is the credential, no JWT is required; the edge's token requirement must exempt these paths
- The register server trusts the `x-user-id` header it receives. The edge proxy is the only component that validates a token and writes that header, so a pod that forwards API calls to register is a second place the header can be set from

---

## Decision

### 1. nginx Pod as File Server

An nginx `Deployment` in the `register` namespace serves the static SPA assets, and serves `index.html` for any path that names no file. In the cluster it receives no API call: the edge sends those to the register server (§2), and Cilium admits the register server's port 8090 only from the edge proxy pods.

```nginx
# Static assets — the regex location wins over the fallback below
location ~* \.(js|css|woff2|svg|png|ico)$ {
    try_files $uri =404;
}

# Everything else — SPA fallback
location / {
    try_files $uri /index.html;
}
```

The image's nginx config also proxies the API paths to the register server, and applies the same `Accept` rule to `/w/`. Docker Compose uses those rules, because it has no edge proxy. In the cluster they are never reached for a path the edge routes to the register server, and a request that does reach one is dropped by Cilium on its way from the frontend pod to the register server.

### 2. Envoy Gateway Terminates TLS and Chooses the Backend

An Envoy Gateway `Gateway` listens on port 443 and terminates TLS using a cert-manager `Certificate`. Its `HTTPRoute`s divide paths into classes, to attach the edge's token rules per class (ADR-INFRA-018 §1), and each rule names the backend that serves it:

| Request | Backend |
|---|---|
| `/w/…` with an `Accept` header containing `text/html` | `frontend:8080` |
| `/w/…` with any other `Accept` header, or none | `register:8090` |
| `/workspaces`, `/distribution`, `/health`, `/docs` | `register:8090` |
| every other path | `frontend:8080` |

The `Accept` rule is the one the image's nginx config applies: a browser navigation sends `text/html` and gets the SPA shell, and a call from the SPA's JavaScript does not. The header match is a regular expression because the header is a list, and Envoy matches the expression against the whole value. Of two rules with the same path match, Gateway API prefers the one with more header matches, so the `text/html` rule is tried first.

The list of API paths exists in two places, the image's nginx config in the `register` repository and the routes here. A live test compares them, so a path added to one and not the other fails the suite.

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
    - matches:
        - path: { type: PathPrefix, value: /workspaces }
        - path: { type: PathPrefix, value: /distribution }
        - path: { type: PathPrefix, value: /health }
        - path: { type: PathPrefix, value: /docs }
      backendRefs: [{ name: register, port: 8090 }]
    - matches: [{ path: { type: PathPrefix, value: / } }]
      backendRefs: [{ name: frontend, port: 8080 }]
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
    # Browser navigation to a capability URL → SPA shell
    - matches:
        - path: { type: PathPrefix, value: /w/ }
          headers:
            - { type: RegularExpression, name: Accept, value: "(?i).*text/html.*" }
      backendRefs: [{ name: frontend, port: 8080 }]
    # API calls
    - matches:
        - path: { type: PathPrefix, value: /w/ }
        - path: { type: Exact, value: /workspaces }
        - path: { type: Exact, value: /health }
      backendRefs: [{ name: register, port: 8090 }]
```

Both rules for `/w/` are on one route, so one `SecurityPolicy` covers both. The `Accept` header selects the backend and no check.

The SPA's own files are public too. The shell at `/`, the bundles and fonts under `/assets/` and `/config.json` are loaded before the browser holds a token, in every authorization mode. They are served by a separate route, `register-static`, which matches only `GET` of those three paths, sends only to `frontend:8080`, and validates no token and calls no OPA. Keeping them off `register-public` leaves the public paths that carry workspace data unchanged, and an OPA outage then refuses the data calls without blanking the page. Nothing that carries workspace data may be served under these paths.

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

### ❌ An Edge With No File Server Behind It

```yaml
# BAD: splitting on Accept at the edge with nowhere to send text/html.
# HTTPRoute can match headers and route to backends, but it cannot serve
# files. index.html lives on disk, not in a Service.
rules:
  - matches:
      - path: { type: PathPrefix, value: /w/ }
    backendRefs: [{ name: register, port: 8090 }]
  - backendRefs:
      - name: ??? # no file server exists here
```

```yaml
# GOOD: the text/html rule names the frontend Service, whose nginx pod holds the files.
```

### ❌ API Calls Forwarded by nginx in the Cluster

```yaml
# BAD: every route's backend is the frontend, and nginx proxies API calls on.
# The register server must then accept x-user-id from the frontend pod, so a
# compromised nginx can call it with any identity.
rules:
  - matches: [{ path: { type: PathPrefix, value: / } }]
    backendRefs: [{ name: frontend, port: 8080 }]
```

```yaml
# GOOD: the edge names register:8090 for the API paths, and Cilium admits that
# port from the edge proxy pods only.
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
| `infra/k8s/gateway/` | `Gateway`, `HTTPRoute` and `SecurityPolicy` resources; `register-public` serves `/w/*`; `register-static` serves the SPA's shell, `/assets/` and `/config.json`; each rule names `frontend` or `register` as its backend |
| `infra/k8s/network-policy/register.yaml` | The register server's port 8090 admitted from the edge proxy pods only |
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
