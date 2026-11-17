# ADR-INFRA-002: Fail-Closed Components Require Availability Guarantees

**Status:** Accepted (§4 awaiting implementation)  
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

### 4. OPA Runs in Its Own Namespace, `opa-system`

OPA is the authorization decision point, so the permissions that deploy the application do not reach it. Two such permissions reach the `register` namespace. The `app` AppProject deploys into `register` and may create `Deployment` and `ConfigMap` objects, which is what OPA and its policy are. The `deployer` Role in `register` grants create, update and delete on the same kinds. Neither reaches `opa-system`. OPA's Application is in the `platform` AppProject.

The network path does not change: Cilium admits OPA's port from the edge proxy pods only, inside a namespace or across one.

The edge proxy names OPA in another namespace, which Gateway API permits only through a `ReferenceGrant` in `opa-system`. The Envoy Gateway controller watches `opa-system` so that it can resolve that Service. In Gateway Namespace Mode a watched namespace gives the controller a Role that may write Services, ConfigMaps and Deployments there. That adds no power over the authorization decision: the controller already writes the proxy's configuration, which decides whether OPA is called at all.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: opa-system
---
# Gateway API: lets the SecurityPolicies in register name the OPA Service here
apiVersion: gateway.networking.k8s.io/v1beta1
kind: ReferenceGrant
metadata:
  name: allow-register-securitypolicies
  namespace: opa-system
spec:
  from:
    - { group: gateway.envoyproxy.io, kind: SecurityPolicy, namespace: register }
  to:
    - { group: "", kind: Service, name: opa }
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

### ❌ OPA in the Application's Namespace

```yaml
# BAD: whoever may deploy into register may rewrite OPA's Deployment or the
# ConfigMap holding allow.rego.
spec:
  project: app
  destination: { namespace: register }
```

```yaml
# GOOD: OPA's Application is in the platform project and deploys into opa-system.
spec:
  project: platform
  destination: { namespace: opa-system }
```

---

## Implementation

| Location | Pattern |
|----------|---------|
| `infra/helm/opa/values.yaml` | `replicaCount: 2` |
| `infra/helm/opa/templates/pdb.yaml` | PDB with `minAvailable: 1` |
| `infra/k8s/gateway/httproute-public.yaml`, `httproute-authenticated.yaml` | `extAuth.failOpen: false` with consequence comment |
| `infra/argocd/apps/opa.yaml` | `destination.namespace: opa-system`, project `platform` (§4) |
| `infra/k8s/gateway/referencegrant.yaml` | The `ReferenceGrant` of §4 |
| `infra/k8s/network-policy/opa-system.yaml` | Default-deny, DNS egress, and OPA's port admitted from the edge proxy pods (§4) |

---

## References

- THREAT-CATALOG T2 (JWT validation, fail-closed by design)
- ADR-012 §7 trust invariants
- Security review finding H5 (OPA single replica)
- ADR-INFRA-018 §2, §4 (the OPA call's place in the filter order, port rules inside the namespace)
- [ADR-INFRA-010](ADR-INFRA-010.md) — SpiceDB infrastructure (also fail-closed, applies §1–§2 of this ADR)
- [ADR-INFRA-002-appendix](../archive/ADR-INFRA-002-appendix.md) — the earlier analysis of OPA's namespace, superseded by §4
