# ADR-INFRA-018: Edge Enforcement by Envoy Gateway, East-West Control by Cilium

**Status:** Accepted (awaiting implementation)
**Date:** 2026-11-15
**Tags:** envoy-gateway, gateway-api, cilium, network-policy, mtls, identity, ext-authz

---

## Context

- An HTTP request carries the credentials that decide access: a JWT, a capability URL, identity headers. Inspecting them in one place gives one filter chain to verify; inspecting them at several hops gives several chains that can disagree.
- A network rule can only enforce a port it can see. A tunnel that carries every pod-to-pod connection on one port hides the application ports from the CNI, and per-service port rules then document intent without enforcing it.
- Identity headers are trusted downstream (ADR-INFRA-009). A header a client sent must be removed before any filter reads headers, and the claims of a validated token are the only source that may write them.
- An authorization call that runs before token validation sees no identity. Filter order is a security property, not a performance setting.
- Without the mesh, nothing encrypts a pod-to-pod connection or proves which workload is calling. The cluster runs on one node, so encryption between nodes protects no connection.

---

## Decision

### 1. Envoy Gateway is the one place an HTTP request is inspected

The external `Gateway` uses the Envoy Gateway `GatewayClass`. Each class of path is one `HTTPRoute`, and each route carries exactly one `SecurityPolicy` holding every setting for it. A second policy on the same route is marked `Conflicted` and has no effect.

```
route                    paths                                   SecurityPolicy
register-static          GET of /, /assets/ prefix, /config.json authorization: Allow every client address
register-public          /w/ prefix, /workspaces, /health        jwt optional + extAuth
register-admin           /admin, /admin/ prefix                  authorization: defaultAction Deny
register-authenticated   / prefix (everything else)              jwt required + Allow any validated token + extAuth
```

`register-static` serves the SPA's own build files, which the browser loads before it holds a token in every authorization mode. It sends only to `frontend:8080`, carries no token check and calls no OPA, so an OPA outage leaves the page loadable and refuses only the data calls.

Each rule names the backend that serves it: `register:8090` for the API paths and `frontend:8080` for files and browser navigation (ADR-INFRA-007 §2). OPA runs in `opa-system` (ADR-INFRA-002 §4), and the SecurityPolicies name its Service there under a `ReferenceGrant`.

The proxy's access log carries no request path. A capability URL holds the workspace key, which is a credential, so the path is left out of every log line. The route name records which class of path a request took.

### 2. The filter order: remove, route, validate, authorize, call OPA

Identity headers are removed by a `ClientTrafficPolicy` on the Gateway, whose `earlyRequestHeaders` act before a route is chosen. An `EnvoyProxy` moves external authorization behind the authorization filter, because the default order runs it before JWT validation.

```yaml
# ClientTrafficPolicy on Gateway register-ingress
headers:
  earlyRequestHeaders:
    remove: [x-user-id, x-user-email, x-user-roles]
---
# EnvoyProxy register-proxy, referenced from the Gateway's infrastructure.parametersRef
filterOrder:
  - name: envoy.filters.http.ext_authz
    after: envoy.filters.http.rbac
```

The resulting chain: headers removed → route chosen → JWT validated, claims written to `x-user-*` → authorization → OPA (`failOpen: false`, ADR-INFRA-002) → upstream.

### 3. The proxy pods run in the Gateway's namespace

Envoy Gateway runs in Gateway Namespace Mode, watching `register` and `opa-system`. The proxy Deployment for `register-ingress` runs in `register`, under that namespace's Pod Security level and NetworkPolicies, and its pods carry `gateway.envoyproxy.io/owning-gateway-name: register-ingress`. `opa-system` is watched because the controller resolves a backend Service only in a namespace it watches.

```hcl
config.envoyGateway.provider.kubernetes = {
  deploy = { type = "GatewayNamespace" }
  watch  = { type = "Namespaces", namespaces = ["register", "opa-system"] }
}
```

### 4. Cilium enforces pod-to-pod reachability on application ports

Every namespace is default-deny. Each allowed flow is one rule naming source pod, destination pod and the destination's container port. No mesh tunnel exists, so the port in the rule is the port on the wire. Kubelet health probes reach pods from the node and need no rule of their own.

```yaml
# register → irmin, enforced on irmin's port
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: irmin } }
  ingress:
    - from: [{ podSelector: { matchLabels: { app.kubernetes.io/name: register } } }]
      ports: [{ protocol: TCP, port: 8080 }]
```

The register server trusts the identity headers it receives, so its port 8090 is admitted from the edge proxy pods only. No other pod can hand it an identity.

The one `world` ingress rule selects the proxy pods and admits their HTTPS container port. Envoy Gateway serves a listener below 1024 from a container port 10000 higher, so the listener on 443 is served from 10443, and Cilium sees 10443.

### 5. Cilium owns the datapath; mutual TLS protects each connection

Cilium replaces kube-proxy (`kubeProxyReplacement: true`, `bpf.masquerade: true`), and k3s starts without kube-proxy.

Each pod-to-pod connection is protected by mutual TLS: both ends present a certificate and each checks the other's. Where the server software cannot check a client certificate, the connection uses one-way TLS and the existing credential proves the caller. TLS checked by the endpoints does not depend on the network layer.

Cilium WireGuard (`encryption.type: wireguard`) encrypts only traffic between nodes. The cluster has one node, so WireGuard encrypts no connection, and it is not a security control.

---

## Code Smells

### ❌ Two SecurityPolicies on one route

```yaml
# BAD: the newer policy is Conflicted. Its OPA call never runs, and nothing fails.
kind: SecurityPolicy
metadata: { name: register-jwt }
spec: { targetRefs: [{ kind: HTTPRoute, name: register-authenticated }], jwt: {...} }
---
kind: SecurityPolicy
metadata: { name: register-opa }
spec: { targetRefs: [{ kind: HTTPRoute, name: register-authenticated }], extAuth: {...} }

# GOOD: one policy per route, carrying jwt, authorization and extAuth together.
```

### ❌ Identity headers removed on the route

```yaml
# BAD: a route filter is not known to run before the token filter writes x-user-*.
rules:
  - filters:
      - type: RequestHeaderModifier
        requestHeaderModifier: { remove: [x-user-id, x-user-email, x-user-roles] }

# GOOD: ClientTrafficPolicy earlyRequestHeaders on the Gateway, before routing (§2).
```

### ❌ External authorization in the default filter order

```yaml
# BAD: no EnvoyProxy filterOrder. OPA runs before JWT validation, receives no
# x-user-roles, and denies every authenticated request.
spec:
  gatewayClassName: eg
  listeners: [...]

# GOOD: infrastructure.parametersRef names the EnvoyProxy that orders ext_authz after rbac.
```

### ❌ The world rule on the listener port

```yaml
# BAD: Cilium sees the container port. A rule on 443 matches nothing, and every
# external request times out.
toPorts: [{ ports: [{ port: "443", protocol: TCP }] }]

# GOOD
endpointSelector:
  matchLabels: { gateway.envoyproxy.io/owning-gateway-name: register-ingress }
ingress:
  - fromEntities: [world]
    toPorts: [{ ports: [{ port: "10443", protocol: TCP }] }]
```

---

## Implementation

| Location | Pattern |
|----------|---------|
| `infra/k8s/gateway/` | GatewayClass, Gateway, Certificate, three HTTPRoutes with one SecurityPolicy each, ClientTrafficPolicy, EnvoyProxy with the access-log format, ReferenceGrant for OPA (§1, §2) |
| `infra/terraform/modules/platform/main.tf` | Envoy Gateway release in Gateway Namespace Mode (§3); Cilium with kube-proxy replacement (§5) |
| `infra/k8s/network-policy/` | Default-deny and per-port rules (§4); `envoy-gateway.yaml` for the proxy's egress; `opa-system.yaml` for OPA |
| `tests/conftest/policy/securitypolicy.rego`, `httproute.rego`, `gateway.rego`, `combined/edge.rego` | Static checks of §1 and §2, including one policy per route |
| `tests/bats/header-security.bats`, `encryption.bats` | Live checks of the filter chain and of the datapath |

---

## Alternatives Rejected

### Istio ambient mode

- **What**: ztunnel carries pod-to-pod traffic in an mTLS tunnel on port 15008, and a waypoint proxy enforces L7 policy.
- **Why rejected**: the tunnel hides application ports from Cilium, so per-service rules are documentation only. Kubelet probes arrive from a rewritten address that every namespace must admit. Four components (istiod, istio-cni, ztunnel, waypoint) do what one edge proxy and the CNI do here.

### Keep kube-proxy

- **What**: Cilium as CNI and NetworkPolicy only; kube-proxy and k3s servicelb own the service datapath.
- **Why rejected**: changing the datapath after the edge is verified could change the edge's behaviour. The datapath is set once, with the edge, and verified with it.

---

## References

- [ADR-INFRA-009](ADR-INFRA-009.md) — infrastructure-asserted identity headers
- [ADR-INFRA-013](ADR-INFRA-013.md) — external ingress datapath
- Envoy Gateway Gateway Namespace Mode: https://gateway.envoyproxy.io/docs/tasks/operations/gateway-namespace-mode/
- Envoy Gateway JWT authentication: https://gateway.envoyproxy.io/docs/tasks/security/jwt-authentication/
