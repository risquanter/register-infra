# ADR-INFRA-002: Fail-Closed Components Require Availability Guarantees

**Status:** Accepted  
**Date:** 2026-03-05  
**Tags:** availability, opa, security, pdb, fail-closed, namespace-isolation

---

## Context

- OPA is called with `failOpen: false` — if OPA is unreachable, the Envoy ext_authz filter returns 403 for **every** request
- A single-replica Deployment causes total service outage during pod restarts (rolling update, OOM kill, node drain)
- The fail-closed posture is architecturally correct (ADR-012, THREAT-CATALOG) — changing it to fail-open is not acceptable
- The consequence: availability of fail-closed components directly equals service availability
- A policy engine co-located with application pods shares their namespace's Pod Security level and policy set; only per-pod NetworkPolicy keeps a compromised application pod from reaching it

---

## Decision

### 1. Minimum 2 Replicas for Fail-Closed Components

Any component configured with `failOpen: false` (or equivalent fail-closed semantics) must run at least 2 replicas in all environments, including dev.

```yaml
# values.yaml
replicaCount: 2
```

### 2. PodDisruptionBudget with minAvailable: 1

A PDB ensures voluntary disruptions (kubectl drain, rolling updates) never remove the last available pod.

```yaml
apiVersion: policy/v1
kind: PodDisruptionBudget
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: opa
```

### 3. Document Fail-Closed Dependencies in Comments

Every `failOpen: false` or equivalent setting must include a comment stating the availability consequence.

```yaml
# SecurityPolicy extAuth
# failOpen: false means OPA unavailability → 403, not allow.
# This is the fail-closed posture required by the threat model.
# Consequence: OPA must have ≥2 replicas + PDB (ADR-INFRA-002).
failOpen: false
```

### 4. OPA Namespace Isolation — Future Improvement (Not Yet Implemented)

OPA should be moved to a dedicated `opa-system` namespace in a future iteration. This is recorded as a decision point to prevent drift, not as a currently implemented pattern.

**Rationale**: OPA is the authorization decision point. In the `register` namespace, the NetworkPolicy `allow-ingress-opa-from-gateway` is the one rule that keeps a compromised application pod from OPA's port. Moving OPA to a separate namespace adds a namespace boundary: its own default-deny, Pod Security level and policy set, which no application pod shares.

**What changes when implemented**:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: opa-system
---
# Cross-namespace NetworkPolicy: only the edge proxy pods in register can reach OPA
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ingress-opa-from-gateway
  namespace: opa-system
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: opa
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: register
          podSelector:
            matchLabels:
              gateway.envoyproxy.io/owning-gateway-name: register-ingress
      ports:
        - { protocol: TCP, port: 9191 }
```

**Why not implemented now**: OPA co-location in `register` namespace reduces latency (ext_authz on every request) and simplifies ArgoCD project scoping. Cilium enforces OPA's port inside the namespace (ADR-INFRA-018 §4), so a compromised application pod is dropped before it reaches OPA. See [ADR-INFRA-002-appendix](ADR-INFRA-002-appendix.md) for the full analysis.

---

## Code Smells

### ❌ Single Replica with Fail-Closed

```yaml
# BAD: one OPA pod + failOpen: false = outage during restarts
spec:
  replicas: 1
  # no PDB
```

```yaml
# GOOD: survives single-pod failure
spec:
  replicas: 2
# + PodDisruptionBudget with minAvailable: 1
```

### ❌ Fail-Closed Component Without Namespace Isolation Plan

```yaml
# BAD: OPA in same namespace as application pods, no documented
# rationale or planned migration path. If asked "why is OPA
# co-located?", the answer should be traceable to a decision.
metadata:
  name: opa
  namespace: register   # same as application pods
# (no ADR documenting this choice)
```

```yaml
# GOOD: co-location documented with explicit future migration plan
metadata:
  name: opa
  namespace: register   # ADR-INFRA-002 §4: co-located for latency;
                        # migration to opa-system planned
```

---

## Implementation

| Location | Pattern |
|----------|---------|
| `infra/helm/opa/values.yaml` | `replicaCount: 2` |
| `infra/helm/opa/templates/pdb.yaml` | PDB with `minAvailable: 1` |
| `infra/k8s/gateway/httproute-public.yaml`, `httproute-authenticated.yaml` | `extAuth.failOpen: false` with consequence comment |
| `infra/helm/opa/values.yaml` (planned) | `namespace: opa-system` when §4 is implemented |

---

## References

- THREAT-CATALOG T2 (JWT validation, fail-closed by design)
- ADR-012 §7 trust invariants
- Security review finding H5 (OPA single replica)
- ADR-INFRA-018 §2, §4 (the OPA call's place in the filter order, port rules inside the namespace)
- [ADR-INFRA-010](ADR-INFRA-010.md) — SpiceDB infrastructure (also fail-closed, applies §1–§2 of this ADR)
- [ADR-INFRA-002-appendix](ADR-INFRA-002-appendix.md) — OPA namespace isolation analysis
