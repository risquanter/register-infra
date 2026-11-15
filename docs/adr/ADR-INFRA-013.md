# ADR-INFRA-013: External Ingress Datapath

**Status:** Accepted (§1 and §3 amended by ADR-INFRA-018, awaiting implementation)
**Date:** 2026-07-08
**Tags:** ingress, gateway-api, servicelb, kube-proxy-replacement, cilium, loadbalancer, network-policy, tls

---

## Context

- External traffic must reach the cluster and terminate at the Envoy Gateway proxy that
  fronts the frontend/API. ADR-INFRA-007 covers what happens *behind* the Gateway
  (SPA serving, routing); this ADR covers how external traffic *physically reaches* it.
- The cluster uses **Cilium as the CNI and the service datapath** (ADR-INFRA-018). The
  port a NetworkPolicy sees is the pod's container port, after the Service is translated.
- Namespaces are **default-deny** (NetworkPolicy). A pod is unreachable — including from
  outside the cluster — unless an explicit allow rule names it.
- Local (k3d) and Hetzner (bare k3s VM) differ only in *how a cluster is provisioned* and
  *how a public IP/port is presented*; the in-cluster ingress mechanism should be identical.

---

## Decision

### 1. LoadBalancer via k3s servicelb (klipper); Cilium replaces kube-proxy

The Envoy Gateway `Gateway` (`gatewayClassName: eg`) provisions a `Service` of type
`LoadBalancer`. **k3s servicelb (klipper)** assigns its `EXTERNAL-IP` and binds the node
port. **k3s starts without kube-proxy**, and Cilium owns the service datapath
(`kubeProxyReplacement: true`, ADR-INFRA-018 §5).

### 2. HTTPS-only Gateway on :443 (no plaintext :80)

The Gateway terminates TLS on 443; there is no plaintext :80 listener — JWTs and
capability URLs (which are themselves credentials) must not cross the wire in cleartext.
The certificate comes from cert-manager: a **self-signed `ClusterIssuer` locally**, an
**ACME (Let's Encrypt) issuer on Hetzner** (the only environment-specific piece; see
TODO Multi-Environment Values Overlay). Manifests: `infra/k8s/gateway/gateway.yaml`,
`infra/k8s/gateway/certificate.yaml`, `infra/k8s/cert-manager/`.

### 3. `world → proxy:10443` NetworkPolicy admits external traffic

Under default-deny, external LoadBalancer traffic arrives at the proxy pod with Cilium
identity `world` and is dropped unless allowed. A single CiliumNetworkPolicy
(`allow-ingress-gateway-from-world`, `network-policy/register.yaml`) admits `world` to the
pods labelled `gateway.envoyproxy.io/owning-gateway-name: register-ingress`, **on their
HTTPS container port only**. Envoy Gateway serves a listener below 1024 from a container
port 10000 higher, so the listener on 443 is served from 10443, the port Cilium sees.
It is the *only* pod in the namespace with a `world` ingress allow — the intended public
front door. Everything else stays default-deny; L7 authz (JWT, capability URLs, OPA
ext_authz) is enforced in the proxy itself (ADR-INFRA-018). Network reachability ≠
authorization.

> **Hetzner note:** verify the external source is still identity `world` there; if the cloud
> LB path presents it as `host`/`remote-node`, extend `fromEntities` accordingly.

---

## Code Smells

### ❌ kube-proxy replacement with kube-proxy still running

```yaml
# BAD: Cilium replaces kube-proxy, but k3s still starts its own. Two
# components program the same service rules.
kubeProxyReplacement: true
# (k3s started without --disable-kube-proxy)

# GOOD: k3s starts with --disable-kube-proxy (local) / disable-kube-proxy: true
# (Hetzner), and Cilium reaches the API server directly.
kubeProxyReplacement: true
k8sServiceHost: 127.0.0.1
k8sServicePort: 6443
```

### ❌ Plaintext listener on the external Gateway

```yaml
# BAD: JWTs and capability URLs (credentials) cross the wire in cleartext
listeners:
  - name: http
    port: 80
    protocol: HTTP

# GOOD: TLS-only; :80 exists only ever as a 301 redirect, never a content listener
listeners:
  - name: https
    port: 443
    protocol: HTTPS
    tls: { mode: Terminate, certificateRefs: [{ name: register-ingress-tls }] }
```

### ❌ Broad `world` allow instead of a proxy-scoped one

```yaml
# BAD: admits external traffic to every pod in the namespace
endpointSelector: {}
ingress:
  - fromEntities: [world]

# GOOD: only the proxy pods, only their HTTPS container port — the single
# intended front door
endpointSelector:
  matchLabels:
    gateway.envoyproxy.io/owning-gateway-name: register-ingress
ingress:
  - fromEntities: [world]
    toPorts: [{ ports: [{ port: "10443", protocol: TCP }] }]
```

---

## Alternatives Rejected

### Keep kube-proxy (Cilium as CNI + NetworkPolicy only)

- **What**: k3s kube-proxy and klipper own the service datapath; `kubeProxyReplacement`
  stays off.
- **Why rejected**: it was required only while Istio ambient ran, because kube-proxy
  replacement stopped istiod and ztunnel from starting (verified 2026-07-08). Without the
  mesh that constraint is gone. Changing the datapath after the edge is verified could
  change the edge's behaviour, so the datapath is set once, with the edge (ADR-INFRA-018 §5).

### Plaintext HTTP :80 ingress

- **What**: expose the Gateway on :80 (simpler, no cert locally).
- **Why rejected**: sends credentials/JWTs/capability URLs in cleartext — unacceptable for
  a CRA/KRITIS-relevant posture. HTTPS-only; an HTTP→HTTPS 301-redirect listener is an
  optional future browser-UX nicety, never a content listener.

### NodePort-only / kubectl port-forward (no ingress Gateway)

- **What**: skip the LoadBalancer Gateway; reach services via NodePort or port-forward.
- **Why rejected**: port-forward is not a usable product surface (see TODO L2 Step 5 —
  "usable exposure"); NodePort alone offers no TLS termination, no L7 policy, no single
  front door. The Gateway is required for a real, secure external entry point.

---

## References

- [ADR-INFRA-018](ADR-INFRA-018.md) — edge enforcement by Envoy Gateway, east-west control by Cilium
- [ADR-INFRA-007](ADR-INFRA-007.md) — SPA serving strategy (what sits behind this Gateway)
- [ADR-INFRA-010](ADR-INFRA-010.md) — SpiceDB runtime
- TODO.md § L2 Step 5 (Usable Exposure), § Multi-Environment Values Overlay
