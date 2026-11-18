# ADR-INFRA-004: Defense-in-Depth — Layered Network and Identity Controls

**Status:** Partly superseded by ADR-INFRA-018. §1–§4, the Code Smells, the Implementation table and the Alternatives Rejected are superseded; §5 is in force.  
**Date:** 2026-03-12  
**Tags:** network-policy, peer-authentication, mtls, defense-in-depth, ambient, hbone, waypoint

---

## Context

> **Superseded by ADR-INFRA-018.** These bullets describe Istio ambient mode, which the cluster no longer runs. They are kept as the context of §1–§4.

- Istio Ambient mode uses HBONE (HTTP-Based Overlay Network Encapsulation) on port 15008 for all intra-namespace pod-to-pod traffic — Cilium sees port 15008 (the tunnel), not the application port inside it
- Cilium NetworkPolicy and Istio PeerAuthentication operate at different layers with different scopes: NetworkPolicy is L3/L4 label-based; PeerAuthentication is SPIFFE identity-based (X.509 certificates issued per service account)
- A waypoint proxy is required for L7 enforcement (JWT validation, header stripping, OPA ext_authz) — without it, only L4 (mTLS identity) and L3 (Cilium) controls are active
- THREAT-CATALOG T1 (mesh bypass prevention) requires that no path to application pods exists that bypasses L7 policy enforcement
- Intra-namespace traffic between trusted application components (register, irmin, OPA, frontend) traverses HBONE — Cilium cannot inspect or filter individual flows inside the tunnel

---

## Decision

### 1. Three Enforcement Layers with Distinct Scopes

> **Superseded by ADR-INFRA-018 §1 and §4.** Envoy Gateway is the L7 enforcement point at the edge, and Cilium enforces pod-to-pod reachability on application ports. No ztunnel layer exists.

Each layer enforces a specific class of controls. No single layer is sufficient alone.

```
Layer   Enforcer              Scope                    What it controls
─────   ─────────────────     ──────────────────────   ───────────────────────────────
L3/L4   Cilium NetworkPolicy  Cross-namespace traffic  Which namespaces can reach which
                              Health probe paths       Kubelet probe SNAT (169.254.7.127)
                              HBONE transport allow    Port 15008 intra-namespace open

L4      ztunnel + PeerAuth    Intra-namespace traffic  SPIFFE identity verification (mTLS)
                              (HBONE tunnel)           Non-mesh processes cannot connect

L7      Waypoint proxy        HTTP-level enforcement   JWT validation, header stripping,
                              (all traffic to pods     OPA ext_authz, path-based AuthZ
                               in waypoint namespace)
```

### 2. HBONE Port 15008 Open Intra-Namespace, Identity-Gated by ztunnel

> **Superseded by ADR-INFRA-018 §4.** No tunnel exists. Per-service application-port rules are the enforced controls, and no rule admits port 15008.

Cilium allows TCP port 15008 between all pods in the same namespace. Per-service application-port rules (e.g. "register → irmin on 8080") are retained as topology documentation but are not enforceable by Cilium in Ambient mode — the application port is inside the encrypted HBONE tunnel.

Intra-namespace access control is enforced by ztunnel (SPIFFE certificate verification) and the waypoint (L7 HTTP policy).

```yaml
# HBONE transport — required for any intra-namespace communication in Ambient
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-hbone-intra-namespace
spec:
  podSelector: {}
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: register
      ports:
        - { protocol: TCP, port: 15008 }
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: register
      ports:
        - { protocol: TCP, port: 15008 }
```

### 3. Waypoint Proxy Required in All Environments (Including Local k3d)

> **Superseded by ADR-INFRA-018 §1–§3.** No waypoint is deployed. JWT validation, header removal and the OPA call run in the Envoy Gateway proxy, in every environment.

A waypoint proxy must be deployed in the `register` namespace in every environment. Without a waypoint, L7 enforcement is completely absent — JWT validation, header stripping, and OPA ext_authz do not run. This applies equally to local development (k3d) and production (Hetzner).

The waypoint does not require TLS termination or external ingress — it processes intra-namespace traffic transparently once deployed as a Gateway resource.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: waypoint
  namespace: register
spec:
  gatewayClassName: istio-waypoint
```

> **Implementation status:** Deployed. Waypoint applied and namespace enrolled
> via `istioctl waypoint apply -n register --enroll-namespace` (2026-03-18).
> All L7 policies (RequestAuthentication, AuthorizationPolicy, EnvoyFilter,
> ext_authz) target the waypoint. See [ADR-INFRA-004-appendix](../archive/ADR-INFRA-004-appendix.md)
> for the security analysis that motivated this decision.

### 4. PeerAuthentication STRICT Per Namespace

> **Superseded by ADR-INFRA-018 §4 and §5.** No PeerAuthentication exists. Kubelet health probes reach pods from the node, not from `169.254.7.127`, and need no rule of their own. Mutual TLS between the endpoints of each connection replaces the mesh's encryption and caller identity.

Every namespace containing application workloads must have PeerAuthentication STRICT. This ensures ztunnel rejects any connection from a process without a valid SPIFFE certificate.

```yaml
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: strict-mtls
  namespace: register
spec:
  mtls:
    mode: STRICT
```

**Kubelet health probes pass under STRICT — no PERMISSIVE exception.** In ambient
mode, ztunnel forwards node-local kubelet health probes to the application even
though STRICT rejects unauthenticated pod traffic. ztunnel SNATs the probe's source
to the link-local address `169.254.7.127` before it enters the pod's netns, so
Cilium sees identity `world` (not `host`) — under default-deny the probe is dropped
unless a CiliumNetworkPolicy admits `fromCIDR: 169.254.7.127/32`. Every probe port
therefore stays STRICT for pod-to-pod traffic while the health check still
succeeds (verified: pods pass HTTP liveness/readiness from scratch under
namespace-wide STRICT with only the CiliumNetworkPolicy). A
port-level PERMISSIVE PeerAuthentication is **unnecessary and strictly weaker** —
see Code Smells.

**This section is the canonical explanation of the probe-SNAT mechanism.** Other
files state one line and link here — do not restate the mechanism elsewhere. The
authoritative list of covered services is the set of `allow-ingress-*-healthcheck`
CiliumNetworkPolicies in `infra/k8s/network-policy/` (register, infra, and argocd
namespaces) — enumerated lists in prose drift; the rules themselves do not.
Exceptions that need no rule: services probed by `exec` on `127.0.0.1` (e.g.
PostgreSQL's `pg_isready`), which never touch the network.

> **Retired exception — SpiceDB gRPC probe (50051).** SpiceDB briefly carried a
> PERMISSIVE exception for a gRPC health probe. Resolved 2026-07-15 as intended:
> the probe was switched to `GET /healthz` on the HTTP gRPC-gateway (:8080) —
> SpiceDB is accessed over **HTTP REST** in this architecture (ADR-INFRA-010),
> not gRPC — and `spicedb-grpc-probe-permissive` was deleted. SpiceDB now follows
> the rule above (`allow-ingress-spicedb-healthcheck`); **no port-level PERMISSIVE
> exception remains in any security namespace.**

**Checklist — enrolling a namespace in the mesh.** A missing probe rule presents
as liveness-probe i/o timeouts and CrashLoopBackOff shortly after enrollment.
Before enrolling, walk this list:

1. Add one `allow-ingress-kubelet-healthcheck` CiliumNetworkPolicy to that
   namespace's network-policy file: `endpointSelector: {}`,
   `fromCIDR: 169.254.7.127/32`, no `toPorts`, and `enableDefaultDeny` false for
   both directions so the rule admits without denying. One rule covers every
   workload in the namespace, including ones added later. `exec` probes are
   unaffected.
2. Namespace default-denies ingress? → confirm HBONE (TCP 15008) intra-namespace
   ingress is allowed, or pod-to-pod calls will drop after enrollment. A policy
   of ours with `podSelector: {}` imposes default-deny itself, so the answer is
   yes wherever `allow-hbone-intra-namespace` is present, whatever the chart
   ships.
3. For any rule that does carry an `endpointSelector`, the rendered pod labels
   must match it — verify against the chart's `_helpers.tpl`, not from memory.

One rule per namespace rather than per service. A process able to source
`169.254.7.127` runs in the node's host network namespace and can already reach
any pod without using the network, so per-port scoping of that source constrains
no attacker the node boundary has not already lost to. The cost it did carry was
a hand-written rule per service, where an omission is invisible until the
workload crash-loops. `tests/bats/health-probes.bats` asserts coverage over the
whole population of probed pods in enrolled namespaces, so an uncovered probe
fails a test rather than a deployment.

Two constraints the probe path imposes on the CNI. Cilium must not run with
`bpf.masquerade=true`, which Istio documents as leaving ambient health checks
non-functional; the iptables implementation is the supported one. A dual-stack
or IPv6 cluster needs `fd16:9254:7127:1337:ffff:ffff:ffff:ffff/128` in the same
rule, because ambient SNATs to a link-local address of each family; this cluster
is IPv4-only (`enable-ipv6: false`).

### 5. DNS Egress Always Allowed

Every default-deny namespace must include a DNS egress rule.

```yaml
egress:
  - to: []
    ports:
      - { protocol: UDP, port: 53 }
      - { protocol: TCP, port: 53 }
```

---

## Code Smells

> **Superseded by ADR-INFRA-018**, whose Code Smells apply. The smells below concern Istio ambient mode.

### ❌ Per-Service NetworkPolicy Without HBONE Allow

```yaml
# BAD: allows register → irmin on port 8080, but Cilium sees port 15008
# (HBONE tunnel). This rule never matches. Traffic is silently dropped
# by default-deny-all. Debugging shows "connection timed out" with no
# Cilium or ztunnel errors — only ztunnel access logs reveal:
#   "maybe a NetworkPolicy is blocking HBONE port 15008"
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-egress-register-to-irmin
spec:
  egress:
    - to:
        - podSelector: { matchLabels: { app.kubernetes.io/name: irmin } }
      ports:
        - { protocol: TCP, port: 8080 }
# (no allow-hbone-intra-namespace rule exists)
```

```yaml
# GOOD: HBONE transport allowed; per-service rules retained as documentation
# allow-hbone-intra-namespace on port 15008 (see Decision §2)
# + per-service rules document intended topology
```

### ❌ AuthorizationPolicy with selector: {} in Ambient Mode

```yaml
# BAD: selector: {} targets all pods. ztunnel is L4-only and silently
# omits HTTP-attribute rules (requestPrincipals, paths). Result: ALLOW
# policy with zero effective rules → implicit deny on all L4 connections.
spec:
  selector: {}
  action: ALLOW
  rules:
    - from:
        - source: { requestPrincipals: ["*"] }
```

```yaml
# GOOD: targetRef scopes policy to the waypoint (L7). ztunnel ignores it.
spec:
  targetRef:
    group: gateway.networking.k8s.io
    kind: Gateway
    name: waypoint
  action: ALLOW
  rules:
    - from:
        - source: { requestPrincipals: ["*"] }
```

### ❌ No Waypoint in Development Environment

```yaml
# BAD: local k3d has no waypoint. L7 enforcement is absent.
# A compromised pod can forge x-user-id headers and reach register
# directly through the HBONE tunnel — no stripping, no JWT check.
# Namespace has: ztunnel (L4) + Cilium (L3). Missing: waypoint (L7).
```

```yaml
# GOOD: waypoint deployed in all environments including local dev.
# L7 enforcement active: JWT validation, header stripping, OPA ext_authz.
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: waypoint
  namespace: register
spec:
  gatewayClassName: istio-waypoint
```

### ❌ NetworkPolicy Without PeerAuthentication

```yaml
# BAD: L3/L4 deny-all but no mTLS — a non-meshed process matching labels
# can connect via plaintext
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
# (no PeerAuthentication in namespace)
```

```yaml
# GOOD: both layers active
# NetworkPolicy: default-deny + HBONE allow + cross-namespace rules
# PeerAuthentication: STRICT
```

### ❌ PERMISSIVE Port Exception for Health Probes

```yaml
# BAD: to admit the kubelet probe, this opens the port to UNauthenticated
# (plaintext) traffic from ANY workload that can reach it. Strictly weaker than
# the CiliumNetworkPolicy approach — and worse on frontend:8080, which is also
# the application-serving port.
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata: { name: frontend-probe-permissive }
spec:
  selector: { matchLabels: { app.kubernetes.io/name: frontend } }
  portLevelMtls:
    8080: { mode: PERMISSIVE }
```

```yaml
# GOOD: the port stays STRICT mTLS for all pod traffic. ztunnel forwards the
# kubelet probe under STRICT. One CiliumNetworkPolicy per namespace admits the
# node-local probe SNAT address to every pod in it, lists no ports, and imposes
# no default-deny of its own (§4).
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: { name: allow-ingress-kubelet-healthcheck, namespace: register }
spec:
  endpointSelector: {}
  enableDefaultDeny: { ingress: false, egress: false }
  ingress:
    - fromCIDR: [169.254.7.127/32]
```

---

## Implementation

> **Superseded by ADR-INFRA-018's Implementation table.** The rows below name Istio files that no longer exist. §5's DNS rule lives in every file under `infra/k8s/network-policy/`.

| Location | Pattern |
|----------|---------|
| `infra/k8s/network-policy/register.yaml` | Default-deny + HBONE allow + per-service rules (topology docs) + DNS egress |
| `infra/k8s/network-policy/infra.yaml` | Default-deny + allow rules + DNS egress for infra ns |
| `infra/k8s/istio/peer-authentication.yaml` | STRICT mTLS for register, argocd, and infra namespaces. Health probe ports stay STRICT — kubelet probes pass via ztunnel + a `169.254.7.127/32` CiliumNetworkPolicy (no PERMISSIVE exceptions) |
| `infra/k8s/istio/authorization-policy.yaml` | AuthorizationPolicy with `targetRef` → waypoint Gateway |
| waypoint (register ns) | Deployed imperatively via `istioctl waypoint apply -n register --enroll-namespace` (Istio runtime object, not a committed manifest) |

---

## Alternatives Rejected

> **Superseded by ADR-INFRA-018.** These alternatives were weighed against Istio ambient mode, which ADR-INFRA-018 retires.

### Cilium L7 Policy (CiliumNetworkPolicy with L7 rules)

- **What**: use CiliumNetworkPolicy L7 HTTP filtering to inspect inside the HBONE tunnel and enforce per-path rules at the CNI layer
- **Why rejected**: Cilium cannot inspect the encrypted HBONE tunnel contents. CiliumNetworkPolicy L7 rules apply to plaintext HTTP connections only. In Ambient mode, all intra-namespace traffic is HBONE-encapsulated. A future Tetragon/Cilium integration may provide L7 awareness of HBONE traffic, at which point per-service Cilium rules could become enforceable.

### Disable Ambient Mode (Use Sidecar Injection Instead)

- **What**: switch from Ambient mode to traditional sidecar mode. Each pod gets an Envoy sidecar that terminates mTLS and exposes the application port to Cilium in plaintext.
- **Why rejected**: sidecar mode increases memory footprint (~100 MB per pod), complicates init container ordering, and requires sidecar lifecycle management. Ambient mode is the strategic direction for Istio. The waypoint proxy provides equivalent L7 enforcement without per-pod sidecars.

### Open HBONE for All Namespaces

- **What**: allow port 15008 cluster-wide instead of per-namespace
- **Why rejected**: cross-namespace HBONE would allow any mesh-enrolled pod in any namespace to initiate connections to pods in the register namespace. Scoping to `namespaceSelector: register` limits HBONE-open traffic to the intra-namespace trust boundary. Cross-namespace traffic (register → infra) uses HBONE tunnels between ztunnel instances in each namespace, controlled by per-service Cilium rules and HBONE allow rules.

---

## References

- THREAT-CATALOG T1 (mesh bypass prevention)
- ADR-012 §7 trust invariants T1–T4
- [ADR-INFRA-009](ADR-INFRA-009.md) — BeyondCorp identity model: header stripping + mesh-injected identity
- CIS Kubernetes Benchmark 5.3 (Network Policies)
- [ADR-INFRA-004-appendix](../archive/ADR-INFRA-004-appendix.md) — archived deep-dive: HBONE security model, attack scenarios, and enforcement layer analysis
- [ADR-INFRA-018](ADR-INFRA-018.md) — edge enforcement by Envoy Gateway, east-west control by Cilium
