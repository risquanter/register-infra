# PLAN-EGC — Envoy Gateway cluster: edge enforcement by Envoy Gateway, east-west control by Cilium

**Status:** Draft, awaiting approval. Ruled 2026-11-09: EGC-D-1 (B, conditional on V-5), EGC-D-2 (A), EGC-D-3 (B), EGC-D-4 (B), EGC-D-6 (A). Open: EGC-D-5, after V-2.
**Written:** 2026-11-09
**Supersedes, once landed:** the Istio ambient layer described in ADR-INFRA-004, ADR-INFRA-009 §1 (location of the filter chain), ADR-INFRA-013 §1 (kube-proxy rationale), ADR-INFRA-015 §2 (identity source of the SpiceDB write gate), the mesh rows of `docs/GITOPS-OPERATIONS.md`, `docs/SECURITY-FLOW.md`, `docs/THREAT-CATALOG.md`, and every tutorial path under `docs/tutorial-paths/`.
**Decision labels:** `EGC-D-<n>`, numbered from 1 in this document.

---

## 1. Goal

The cluster keeps every security property the current records name, and reaches it with two components instead of four. **Envoy Gateway** — the Envoy proxy driven by the CNCF Envoy Gateway control plane through the Kubernetes Gateway API — becomes the single point where HTTP requests are inspected: TLS termination, identity-header stripping, JWT (JSON Web Token, the signed login token Keycloak issues) validation, claim-to-header injection, path authorization, and the OPA (Open Policy Agent) external-authorization call. **Cilium**, already the CNI (Container Network Interface, the plugin that gives pods their addresses), becomes the single point where pod-to-pod reachability is enforced, now on real application ports because no tunnel hides them. Istio's four parts — istiod, istio-cni, ztunnel and the waypoint — are removed.

Two rulings from the session of 2026-11-09 fix the direction and are not re-decided here:

- The edge enforcer is Envoy Gateway and the east-west enforcer is Cilium. Istio ambient is retired.
- "One SpiceDB per tenant" is weighed in every later decision that touches the authorization store. In this plan that bears on EGC-D-4.

The end state is documented as a tutorial path, in the style of the existing `docs/tutorial-paths/`, and that documentation supersedes the current set. Phase 6 below is that work and is part of this plan's scope.

## 2. What changes and what does not

Unchanged, and relied on: k3s, Cilium as CNI, cert-manager and its two issuers, ArgoCD with its four AppProjects and the Image Updater, Kyverno, OPA with `infra/helm/opa/policies/allow.rego`, Keycloak, SpiceDB, PostgreSQL, SOPS/age secrets, k3s servicelb as the LoadBalancer implementation, HTTPS-only on 443, the frontend nginx pod with its Accept-header routing (ADR-INFRA-007 §1), the application's identity contract (`x-user-id`, `x-user-email`, `x-user-roles` headers; register ADR-012 §5–§6).

Removed: the four Istio Helm releases in `infra/terraform/modules/platform/main.tf`, the waypoint, every `security.istio.io` and `networking.istio.io` resource under `infra/k8s/istio/` and `infra/k8s/opa/ext-authz-filter.yaml`, the `istio.io/dataplane-mode: ambient` namespace label (`meshEnroll` in `infra/helm/namespaces/values.yaml`), the `istioctl` pin in `mise.toml`, and the HBONE (HTTP-Based Overlay Network Encapsulation, Istio's pod-to-pod tunnel on port 15008) allow rules.

Added: one Envoy Gateway Helm release, one `GatewayClass`, the `Gateway` moved to that class, three `HTTPRoute`s replacing the one, three `SecurityPolicy` resources, rewritten NetworkPolicies on real ports, Cilium values for encryption and (EGC-D-2) kube-proxy replacement, rewritten conftest policies and BATS suites, one new ADR and amendments to six, and the new tutorial set.

## 3. Design

### 3.1 Request path

```
Internet ──HTTPS 443──▶ Envoy Gateway proxy pod            (L7: strip x-user-*, JWT, claim headers,
                         (namespace: see EGC-D-1)             path authorization, OPA ext_authz)
                              │ plaintext HTTP, pod IP → pod IP, port 8080
                              ▼
                         frontend (nginx)                   serves SPA, proxies API by Accept header
                              │ port 8090
                              ▼
                         register ──8080──▶ irmin            per-port Cilium rules, now enforceable
                              ├──5432──▶ postgresql (infra)
                              ├──8080──▶ spicedb (infra)
                              └──8080──▶ keycloak (infra, JWKS fetch is the gateway's, not register's)
```

Cilium sees every hop above with its real source pod, destination pod and port. ADR-INFRA-004 §2 states today's limit: per-service application-port rules "are not enforceable by Cilium in Ambient mode." That limit is lifted by removing the tunnel, so the per-service rules already written as documentation in `infra/k8s/network-policy/register.yaml` become the enforced controls.

### 3.2 Edge resources, written out

The three public-versus-authenticated classes come from the current `AuthorizationPolicy` set in `infra/k8s/istio/authorization-policy.yaml`: public `/w/*`, exact `/workspaces`, exact `/health`; denied `/admin` and `/admin/*`; everything else requires a validated JWT. Envoy Gateway attaches a `SecurityPolicy` to an `HTTPRoute`, so each class is one route.

```yaml
# infra/k8s/gateway/gatewayclass.yaml  (new)
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
```

```yaml
# infra/k8s/gateway/gateway.yaml  (replaces infra/k8s/istio/ingress-gateway.yaml, Gateway part)
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: register-ingress
  namespace: register
spec:
  gatewayClassName: eg
  listeners:
    - name: https
      port: 443                      # ADR-INFRA-013 §2: HTTPS only, no :80 listener
      protocol: HTTPS
      allowedRoutes:
        namespaces: { from: Same }
      tls:
        mode: Terminate
        certificateRefs:
          - name: register-tls       # existing cert-manager Certificate
```

```yaml
# infra/k8s/gateway/httproute-public.yaml  (new)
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
      filters:
        - type: RequestHeaderModifier
          requestHeaderModifier:
            remove: [x-user-id, x-user-email, x-user-roles]   # ADR-012 §6 / T3
      backendRefs: [{ name: frontend, port: 8080 }]
```

```yaml
# infra/k8s/gateway/httproute-admin.yaml  (new)
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: register-admin
  namespace: register
spec:
  parentRefs: [{ name: register-ingress }]
  rules:
    - matches:
        - path: { type: Exact, value: /admin }
        - path: { type: PathPrefix, value: /admin/ }
      backendRefs: [{ name: frontend, port: 8080 }]
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: register-admin-deny
  namespace: register
spec:
  targetRefs:
    - { group: gateway.networking.k8s.io, kind: HTTPRoute, name: register-admin }
  authorization:
    defaultAction: Deny            # no rules: every request to these paths is 403
```

```yaml
# infra/k8s/gateway/httproute-authenticated.yaml  (new)
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: register-authenticated
  namespace: register
spec:
  parentRefs: [{ name: register-ingress }]
  rules:
    - matches:
        - path: { type: PathPrefix, value: / }
      filters:
        - type: RequestHeaderModifier
          requestHeaderModifier:
            remove: [x-user-id, x-user-email, x-user-roles]
      backendRefs: [{ name: frontend, port: 8080 }]
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: register-jwt
  namespace: register
  annotations:
    register-infra/issuer-sync: "http://keycloak.infra.svc.cluster.local/realms/register"  # ADR-INFRA-001 §2
spec:
  targetRefs:
    - { group: gateway.networking.k8s.io, kind: HTTPRoute, name: register-authenticated }
  jwt:
    providers:
      - name: keycloak
        issuer: "http://keycloak.infra.svc.cluster.local/realms/register"
        audiences: ["register-api"]
        remoteJWKS:
          uri: "http://keycloak.infra.svc.cluster.local/realms/register/protocol/openid-connect/certs"
        claimToHeaders:
          - { claim: sub,                header: x-user-id }
          - { claim: email,              header: x-user-email }
          - { claim: realm_access.roles, header: x-user-roles }   # array claim: see §7 check V-2
  authorization:
    defaultAction: Deny
    rules:
      - name: any-authenticated
        action: Allow
        principal:
          jwt:
            provider: keycloak
            scopes: []            # presence of a validated token is the condition, as today's requestPrincipals: ["*"]
```

```yaml
# infra/k8s/gateway/securitypolicy-opa.yaml  (replaces infra/k8s/opa/ext-authz-filter.yaml)
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: register-opa
  namespace: register
spec:
  targetRefs:
    - { group: gateway.networking.k8s.io, kind: HTTPRoute, name: register-public }
    - { group: gateway.networking.k8s.io, kind: HTTPRoute, name: register-authenticated }
  extAuth:
    grpc:
      backendRefs: [{ name: opa, port: 9191 }]      # port from infra/helm/opa/values.yaml
    timeout: 100ms                                  # from today's ext-authz-filter.yaml (0.1s)
    failOpen: false                                 # ADR-INFRA-002: fail closed
    bodyToExtAuth:
      maxRequestBytes: 8192                         # from today's with_request_body
```

The order of operations inside Envoy for the authenticated route is: header removal (route filter), JWT validation and claim injection, authorization, external authorization, upstream. That is the chain ADR-INFRA-009 §1 lists for the waypoint. The Rego in `allow.rego` reads `x-user-roles` and is unchanged, subject to check V-2.

### 3.3 East-west: Cilium

Cilium chart values in `infra/terraform/modules/platform/main.tf` become:

```hcl
set { name = "cni.exclusive"          value = "true"  }   # no second CNI plugin remains
set { name = "encryption.enabled"     value = "true"  }   # EGC-D-3
set { name = "encryption.type"        value = "wireguard" }
set { name = "kubeProxyReplacement"   value = "true"  }   # EGC-D-2 ruled A; was blocked only by ambient (ADR-INFRA-013)
set { name = "k8sServiceHost"         value = var.k8s_api_host }  # required with kpr: Cilium must reach the API server without kube-proxy's ClusterIP (Cilium kpr docs)
set { name = "k8sServicePort"         value = "6443"  }   # k3s API server port
set { name = "bpf.masquerade"         value = "true"  }   # EGC-D-2 ruled A; was blocked only by ambient probes (ADR-INFRA-004 §4)
set { name = "operator.replicas"      value = "1"     }
```

With kube-proxy replacement on, k3s itself starts without kube-proxy: `--disable-kube-proxy` joins the `--k3s-arg` list in `infra/terraform/envs/local/main.tf` and `disable-kube-proxy: true` joins `/etc/rancher/k3s/config.yaml` in `infra/terraform/envs/hetzner/cloud-init.yaml`. k3s servicelb (klipper) stays and is checked against the eBPF datapath by V-6, which is now a mandatory check. The clean end state is reached in one platform change, which is the reason EGC-D-2 was ruled A: a datapath changed later could change edge behaviour verified earlier.

NetworkPolicies in `infra/k8s/network-policy/register.yaml`: `default-deny-all` and `allow-egress-dns` stay. Removed: `allow-hbone-intra-namespace`, `allow-ingress-from-waypoint`, `allow-ingress-opa-from-waypoint`, `allow-egress-waypoint-to-opa`, `allow-egress-waypoint-to-register`, `allow-egress-waypoint-to-istiod`, `allow-egress-ingress-gateway-to-istiod`, `allow-ingress-frontend-from-waypoint`, and the three `allow-ingress-*-healthcheck` CiliumNetworkPolicies whose `169.254.7.127/32` source was ztunnel's probe SNAT (ADR-INFRA-004 §4), subject to check V-4. Kept and now enforced: `allow-egress-register-to-irmin`, `allow-ingress-irmin-from-register`, `allow-egress-frontend-to-register`, `allow-egress-postgres`, `allow-egress-keycloak`, `allow-egress-spicedb`. Added:

```yaml
# ingress to frontend:8080 and opa:9191 from the Envoy proxy pods only.
# Source namespace/labels depend on EGC-D-1; written here for the Envoy Gateway default.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-ingress-frontend-from-gateway, namespace: register }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: frontend } }
  ingress:
    - from:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: envoy-gateway-system } }
          podSelector: { matchLabels: { gateway.envoyproxy.io/owning-gateway-name: register-ingress } }
      ports: [{ protocol: TCP, port: 8080 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-ingress-opa-from-gateway, namespace: register }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: opa } }
  ingress:
    - from:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: envoy-gateway-system } }
          podSelector: { matchLabels: { gateway.envoyproxy.io/owning-gateway-name: register-ingress } }
      ports: [{ protocol: TCP, port: 9191 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-ingress-register-from-frontend, namespace: register }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: register } }
  ingress:
    - from: [{ podSelector: { matchLabels: { app.kubernetes.io/name: frontend } } }]
      ports: [{ protocol: TCP, port: 8090 }]
```

The `world → 443` CiliumNetworkPolicy of ADR-INFRA-013 §3 moves to the namespace that holds the proxy pods and selects them by the owning-gateway label. The proxy pods also need egress to the Keycloak JWKS endpoint (`infra` namespace, port 8080) and to `opa:9191`; those two egress rules are written in the proxy namespace's policy file, `infra/k8s/network-policy/envoy-gateway.yaml` (new).

### 3.4 Transport security without the mesh

`docs/THREAT-CATALOG.md` H3, M5 and the cross-cutting invariant record that database, SpiceDB and ArgoCD connections are plaintext inside ztunnel's encryption. Removing ztunnel makes them plaintext on the pod network. EGC-D-3 rules the posture: Cilium WireGuard between nodes, and native TLS with client-side certificate verification on the connections the table marks ruled. Every TLS client is configured to refuse a server that presents no valid certificate, so a layer removed later fails the connection instead of downgrading it. ADR-INFRA-018 records this posture as the replacement for the catalog's invariant.

The table lists every connection that crosses a pod boundary in this plan's end state and in PLAN-WSS stage A. The three connections the catalog names are ruled; the remaining four are EGC-D-6.

| Connection | Carries | Server side | Client side | Status |
|---|---|---|---|---|
| register, Keycloak, resolver → PostgreSQL | database credentials, hashed workspace keys | Bitnami `postgresql` chart (`infra/argocd/apps/postgresql.yaml`) `tls.enabled` with a cert-manager Certificate | JDBC and `KC_DB_URL` `sslmode=verify-full`; `verify-ca` would accept any certificate the issuer signed, `verify-full` also checks the Service name (my reading of the libpq modes) | ruled, EGC-D-3 |
| register, runner → SpiceDB | preshared keys, relationships | `--grpc-tls-cert-path` and `--grpc-tls-key-path` on the SpiceDB server (SpiceDB's own flags), certificate from cert-manager, in `infra/helm/spicedb/` | gRPC channel with the cluster CA bundle | ruled, EGC-D-3 |
| browser, CLI → ArgoCD server | admin session | `server.insecure=false`, cert-manager Certificate | the ArgoCD `HTTPRoute` re-encrypts to the server through `BackendTLSPolicy` | ruled, EGC-D-3 |
| Envoy Gateway → register | workspace key, user data | register serves plain HTTP on 8090 today; a TLS listener is register-side work | `BackendTLSPolicy`, Gateway API `v1alpha3`, supported by Envoy Gateway, CA from a ConfigMap | EGC-D-6 |
| Envoy Gateway → OPA | JWT, request body | the `envoy_ext_authz_grpc` plugin's documented keys (`addr`, `path`, `dry-run`, `enable-reflection`, message sizes, `skip-request-body-parse`, `enable-performance-metrics`) name no TLS setting for its listener; check V-10 | `BackendTLSPolicy` on the ext-auth backend; whether Envoy Gateway applies it to an ext-auth `backendRef` is check V-11 | EGC-D-6 |
| Envoy Gateway → resolver | workspace key | new code in PLAN-WSS; TLS from the first version | `BackendTLSPolicy`; check V-11 | EGC-D-6 |
| register → Irmin | design data | `irmin graphql` is started with `--port`, `--address`, `--root` in `register/containers/prod/Dockerfile.irmin-prod` and no TLS flag; whether the command has one is check V-12 | register's Irmin client URL | EGC-D-6 |

### 3.5 Platform install

`infra/terraform/modules/platform/main.tf`: the `istio_base`, `istio_cni`, `ztunnel`, `istiod` releases are deleted; one release is added:

```hcl
resource "helm_release" "envoy_gateway" {
  depends_on       = [helm_release.cilium]
  name             = "eg"
  repository       = "oci://docker.io/envoyproxy"     # vendor's own OCI registry, ADR-INFRA-012 §2
  chart            = "gateway-helm"
  version          = var.envoy_gateway_version          # exact pin, ADR-INFRA-012 §3; cooldown §4
  namespace        = "envoy-gateway-system"
  create_namespace = true
}
```

`var.envoy_gateway_version` is added to `variables.tf` of the module and both envs. `istioctl` leaves `mise.toml`; no new CLI is needed, because every Envoy Gateway resource is applied by ArgoCD from `infra/k8s/`.

**Version selection, done 2026-11-09.** The chart installs CRDs and ClusterRoles, so it is T1 under ADR-INFRA-012 §1, and §4 sets 90 days for a new adoption and 14 days for a patch. The clock is read on the minor line's first release for the adoption and on the patch's release for the patch; this reading is the plan's and is stated so it can be corrected.

| Line | First release | Age on 2026-11-09 | 90-day rule | Latest patch | Patch age | 14-day rule |
|---|---|---|---|---|---|---|
| 1.10 | 2026-11-06 | 3 days | fails | 1.10.0 | 3 days | — |
| 1.9 | 2026-08-14 | 87 days | fails by 3 days | 1.9.3, 2026-10-26 | 14 days | passes |
| 1.8 | 2026-05-12 | 181 days | passes | 1.8.6, 2026-10-26 | 14 days | passes |

Pin: **`v1.8.6`**. The user's fallback rule (newest release at least 3 days old) would select 1.10.0; it is not needed. Approval record for `variables.tf`:

```
# Vendor: Envoy proxy / CNCF — https://github.com/envoyproxy/gateway
# Security disclosure: SECURITY.md — envoy-gateway-security@googlegroups.com, 3-business-day acknowledgement, 90-day disclosure
# Pinned: v1.8.6 (chart oci://docker.io/envoyproxy/gateway-helm)
# Cooldown elapsed: line 1.8 released 2026-05-12 → adopted 2026-11-09 (181 days ≥ 90, T1 new adoption); patch 1.8.6 released 2026-10-26 (14 days ≥ 14, T1 patch)
# Approved: ADR-INFRA-012. Reviewed: 2026-11-09
```

Supply-chain review for the pin: no account takeover, malicious release or registry compromise affecting `envoyproxy/gateway` was found in the GitHub Advisory Database or in a web search for 2026; the published advisories are ordinary code vulnerabilities (Lua extension policies CVE-2026-22771 and CVE-2026-53713, a GatewayNamespaceMode information disclosure CVE-2026-53714 fixed in 1.8.1, dependency CVEs), all fixed at or below 1.8.6. The 1.9.3 notes carry a notice that the distroless Envoy image trusts compromised eMudhra intermediate CAs and recommend overriding the image to `distroless-v1.39.6`; whether 1.8.6's Envoy 1.38.8 image carries the same trust store is unverified and is check V-9. The 1.9 line adds nineteen breaking changes over 1.8, none of which touches a resource this plan writes, so the later move to 1.9 is a minor update under the 30-day rule.

The `envoy-gateway-system` namespace is added to `infra/helm/namespaces/values.yaml` with `podSecurity.enforce: restricted`, subject to check V-5. `meshEnroll` is removed from every entry and from `templates/namespaces.yaml`.

### 3.6 Gateway namespace and Pod Security — EGC-D-1

Envoy Gateway by default runs the proxy Deployment for every Gateway in its own controller namespace. Gateway Namespace Mode (`config.envoyGateway.provider.kubernetes.deploy.type: GatewayNamespace`) runs it in the Gateway's namespace instead. **Verified 2026-11-09:** the mode exists on the 1.8 line (named in the 1.8.0 release notes and in the 1.8.1 security fix), so its availability at the pin is no longer an open premise. Its documented constraints: not combinable with merged Gateways (not used here); with an explicit watched-namespace list the controller gets a namespace-scoped Role in each listed namespace, with a namespace selector it needs a ClusterRole. Unverified and left to V-5: whether the proxy pod satisfies `restricted` Pod Security in the `register` namespace. See §6.

## 4. Phases

Each phase ends with a fresh local bring-up from Terraform and a green regression run. There is no in-place migration: the current cluster is inventoried, torn down completely and recreated from scratch (Phase 0b). Hetzner is not yet provisioned (TODO.md Phase 4 gate).

| Phase | Work | Done when |
|---|---|---|
| 0a | Rule EGC-D-5 after V-2. Write ADR-INFRA-018 (§5). Amend ADR-INFRA-004, 007, 009, 013, 015, 002-appendix. Record the register-repo ADR-012 amendment and the IMPLEMENTATION-PLAN L2.0 exit-criterion rewording as tasks in that repository. | ADRs merged; this plan's open-decisions list is empty |
| 0b | Inventory the current cluster and strip it down. Record: `k3d cluster list`, `helm list -A`, `kubectl get ns`, `kubectl get crd \| grep -E 'istio\|gateway'`, `kubectl -n argocd get applications`, Terraform state (`terraform -chdir=infra/terraform/envs/local state list`). Tear down: `terraform -chdir=infra/terraform/envs/local destroy`, then `k3d cluster delete <name>` and `k3d registry delete <name>` for anything Terraform did not own, then `docker volume ls` for leftover k3d volumes. The inventory is kept in `docs/plans/EGC-PHASE-0B-INVENTORY.md` (new) as the record of what the Istio-era cluster held. | `k3d cluster list` empty; `docker ps` shows no k3d container; Terraform state empty |
| 1 | Platform: Terraform module per §3.5 and §3.3 values; k3s without kube-proxy in both envs; `mise.toml` without istioctl; namespaces chart without `meshEnroll`. | `mise run tf:apply local` succeeds; `cilium status` reports `KubeProxyReplacement: True` and `Encryption: Wireguard`; V-6 passes |
| 2 | Edge: manifests of §3.2 under `infra/k8s/gateway/`; delete `infra/k8s/istio/` and `infra/k8s/opa/ext-authz-filter.yaml`; cert-manager Certificate unchanged. | checks V-1, V-2, V-3 pass |
| 3 | East-west: NetworkPolicies per §3.3; `infra/k8s/network-policy/envoy-gateway.yaml`. | check V-4 passes; `network-isolation.bats` extended with per-port intra-namespace cases passes |
| 4 | OPA, SpiceDB, PostgreSQL, ArgoCD: `allow.rego` adjusted only if V-2 requires; EGC-D-4 outcome implemented; the three ruled rows of §3.4: cert-manager Certificates `postgresql-tls`, `spicedb-tls`, `argocd-server-tls` (names chosen here), chart values and client settings as the table states; the EGC-D-6 rows this plan covers. | `tests/opa/allow_test.rego` green; `spicedb*.bats` green; V-8 passes |
| 5 | Tests: conftest policies for `SecurityPolicy`, `HTTPRoute`, `Gateway` replace `envoyfilter.rego`, `peerauthentication.rego`, `requestauthentication.rego`, `authorizationpolicy.rego`; `mtls-enforcement.bats` replaced by `encryption.bats`; `health-probes.bats` rewritten; `header-security.bats`, `opa-authz.bats`, `admin-path-deny.bats` retargeted. | `mise run test` green in strict mode |
| 6 | Documentation: the tutorial set of §8 written to the `doc-writing-style` rules; `GITOPS-OPERATIONS.md` glossary rows replaced; `SECURITY-FLOW.md`, `THREAT-CATALOG.md`, `TESTING.md`, `START-HERE.md` rewritten; Istio-era documents moved to `docs/archive/`. | A reader following `START-HERE.md` reaches the §1 end state on k3d with no reference to Istio |

## 5. ADR alignment

| Record | Effect |
|---|---|
| ADR-INFRA-018 (new, this plan) | Edge enforcement by Envoy Gateway; east-west by Cilium on application ports; transport posture per EGC-D-3; the request path of §3.1 |
| ADR-INFRA-004 | §1 three-layer table, §2 HBONE rule, §3 waypoint, §4 PeerAuthentication and probe SNAT: superseded by ADR-INFRA-018. §5 DNS egress stands. Appendix archived |
| ADR-INFRA-007 | §2 "Istio Gateway for TLS termination only" → Envoy Gateway; §3 AuthorizationPolicy exception → the `register-public` HTTPRoute. §1 and §4 stand |
| ADR-INFRA-009 | §1 chain relocates from waypoint to Envoy Gateway SecurityPolicy; §2–§3 stand |
| ADR-INFRA-013 | §1 "k3s kube-proxy is kept" and the Alternatives entry rejecting kpr are superseded by EGC-D-2 (A): kube-proxy disabled, Cilium owns the service datapath; §3 rule moves with the proxy namespace (EGC-D-1); §2 stands |
| ADR-INFRA-015 | EGC-D-4 ruled B: §1 (separate preshared keys per caller) stands; §2–§3 (the ext_authz write gate keyed on SPIFFE identity and its relation allowlist) are retired; a new section records that the tenant boundary is a store boundary, one SpiceDB per tenant, to be realised in PLAN-WSS; the residual (a compromised instance may write any relation type of its own tenant's store) is stated as accepted |
| ADR-INFRA-002 appendix | OPA call path: waypoint → Envoy Gateway; fail-closed and replica rules stand |
| ADR-INFRA-001, 003, 005, 006, 008, 010, 011, 012, 014, 016, 017 | Compliant, no change |
| register ADR-012 (sibling repository `register`) | §1 names Istio ambient and §7 T1 names "the Istio waypoint". Amendment is register's work; recorded once in `register/docs/dev/TODO.md` by this plan's Phase 0 |

Contradictions the ruling creates, quoted, each resolved by the amendment above: ADR-INFRA-004 §3 "A waypoint proxy must be deployed in the register namespace in every environment"; ADR-INFRA-013 Alternatives "Keep kube-proxy; do not enable kpr" (its premise, ambient, is gone); ADR-INFRA-015 §2 "evaluated against the caller's mTLS-verified SPIFFE identity, never the bearer token"; THREAT-CATALOG cross-cutting invariant "All namespaces with istio.io/dataplane-mode: ambient MUST have the Istio ambient mesh active".

## 6. Open decisions

**EGC-D-1 — ruled B on 2026-11-09, conditional on V-5.** Gateway Namespace Mode with the watched-namespace list `[register]`. If V-5 reports a Pod Security violation for the proxy pod, the fallback to A is applied in Phase 2 without a new ruling: the deploy type value reverts to the default and the two policy files move to `envoy-gateway-system`. Premises verified 2026-11-09 (§3.6). The options as presented follow, kept as the record.
Goal: fix the namespace the `world → 443` rule, the proxy egress rules and the Pod Security level apply to.
A) Controller namespace `envoy-gateway-system` (Envoy Gateway default). Pros: one namespace for controller and proxies, the layout the project's documentation describes; no cross-namespace RBAC for the controller. Cons: cross-namespace NetworkPolicies to frontend and OPA; a second namespace in the policy and test matrix. Example: `kubectl -n envoy-gateway-system get pods` shows controller and the `register-ingress` proxy side by side.
B) Gateway Namespace Mode with the explicit watched-namespace list `[register]`: proxies in `register`, controller in `envoy-gateway-system` with a namespace-scoped Role in `register`. Pros: the frontend and OPA ingress rules and the `world → 443` rule are intra-namespace; the proxy runs under the `restricted` Pod Security level `register` already enforces; the mode exists at the pin. Cons: the proxy's ServiceAccount shares the namespace with application workloads; whether the proxy pod passes `restricted` is V-5 and runs in Phase 2. Example: `kubectl -n register get pods` lists the proxy next to register and irmin.
Recommendation (mine): B. The one remaining check, V-5, fails loudly at admission if the proxy's security context is not `restricted`, and the fallback is A by changing one Helm value and moving two policy files.

**EGC-D-2 — ruled A on 2026-11-09.** Cilium kube-proxy replacement and eBPF masquerade are enabled in this plan; k3s starts without kube-proxy in both environments; V-6 is mandatory. Reason recorded: a datapath changed after the edge is verified could change the edge's behaviour, so the plan aims for the clean end state in one change.

**EGC-D-3 — ruled B on 2026-11-09.** Cilium WireGuard on, plus native TLS with client-side certificate verification on the three connections `docs/THREAT-CATALOG.md` names: PostgreSQL, SpiceDB, ArgoCD. The settings are the ruled rows of §3.4.
The user's rationale, recorded. Option A's same-node plaintext is safe only while a host kernel the attacker does not hold separates two pods, and WireGuard exists only while Cilium is the network layer. A later move to another runtime or orchestrator removes WireGuard without any error. Native TLS with verification on the client is independent of the network layer, and a server that stops offering TLS makes the client's connection fail. The measure therefore survives an architecture change or fails loudly, which is the property the user asked for.
Facts the ruling rests on. Under `solo5-hvt` and under Kata a guest's packets leave through a TAP device into the host kernel, so two unikernels on one host stand where two pods on one node stand and the host-root argument of option A still holds there. The argument does not hold for a layout without Cilium, which is the case the ruling guards. The TLS ruled is one-way: the client verifies the server's certificate. The client identity that ztunnel's certificates carried is replaced by Cilium's label identity in ADR-INFRA-018, not by client certificates.
Options as presented, kept for the record: A) WireGuard only, same-node plaintext recorded. B) A plus native TLS per service. C) no encryption, single node only.

**EGC-D-4 — ruled B on 2026-11-09.** ADR-INFRA-015's separate keys per caller stay; its ext_authz write gate is retired; Cilium admits SpiceDB only from register pods and the runner; "one SpiceDB per tenant" is the recorded tenant boundary, realised in PLAN-WSS (WSS-D-3). The register repository's IMPLEMENTATION-PLAN L2.0 exit criterion is reworded there to stop claiming credential-level scoping.

**EGC-D-5 — Keycloak roles header format.**
Goal: fix how `realm_access.roles`, an array claim, reaches OPA. Not rulable until check V-2 runs; listed so the plan's decision list is complete. If Envoy Gateway emits a JSON array string, nothing changes. If it emits a joined string or fails, the options are: adjust `allow.rego` to the emitted form, or map roles to a single-valued claim in the Keycloak realm (`infra/helm/keycloak/realms/*.json`).

**EGC-D-6 — ruled A on 2026-11-09.** This plan covers the three THREAT-CATALOG connections, and the OPA and resolver connections when V-10 and V-11 pass. Envoy Gateway → register gets TLS at PLAN-WSS stage B and register → Irmin at stage C, and PLAN-WSS §3.1, §5.2 and §5.3 record those two obligations. The options as presented follow, kept as the record.
Goal: decide whether the four remaining connections of §3.4 get native TLS in this plan or at the PLAN-WSS stage that rebuilds their component. EGC-D-3 fixes the posture; this decision fixes where it is paid for.
A) This plan covers the three ruled connections, and Envoy Gateway → OPA and Envoy Gateway → resolver when V-10 and V-11 pass. Envoy Gateway → register gets TLS at PLAN-WSS stage B, where the service becomes a unikernel linking `ocaml-tls`. register → Irmin gets TLS at stage C, where the store moves inside the unikernel (C1) or the Irmin image is rebuilt (C2). Pros: a TLS listener is built once, in the component that survives. Cons: until stage B the workspace key and the design data cross the pod network under Cilium policy only, with same-node plaintext, and the catalog records that. Example: `cilium monitor` on the node shows a register → Irmin GraphQL body in clear until stage C.
B) All seven connections in this plan. Pros: one posture from phase 4 on. Cons: a TLS listener and certificate reload in register's current native image, which stage B replaces; for Irmin, either a TLS-terminating second container in the store pod or an Irmin build change, both of which stage C removes.
Recommendation (mine): A, because the two connections option B adds work to belong to components PLAN-WSS replaces, and the connections carrying long-lived credentials are the three already ruled. Condition: if V-10 fails, the OPA row is recorded as plaintext under Cilium policy and the OPA image joins the Irmin row's treatment.

## 7. Verification

| Check | Command | Expected |
|---|---|---|
| V-1 forged header stripped | `curl -sk https://localhost:8443/workspaces -H 'x-user-id: 00000000-0000-0000-0000-000000000001' -o /dev/null -w '%{http_code}'` and the register access log | register logs no `x-user-id`; code is 200 or 401 per route, never 403 from a forged identity (`header-security.bats`) |
| V-2 roles claim shape | token with roles `[analyst]`; `kubectl -n register logs deploy/opa` for `x-user-roles` | header is a JSON array string parseable by `allow.rego`; if not, EGC-D-5 |
| V-3 no token on protected route | `curl -sk https://localhost:8443/api/anything -o /dev/null -w '%{http_code}'` | `401` |
| V-4 kubelet probes under default-deny | `kubectl -n register get pods` after deleting the healthcheck CiliumNetworkPolicies | all Ready; if CrashLoopBackOff, a `fromEntities: [host]` rule is added and §3.3 updated |
| V-5 proxy pod under `restricted` | `kubectl -n register get pods -l gateway.envoyproxy.io/owning-gateway-name=register-ingress`; `kubectl -n register get events --field-selector reason=FailedCreate` | pod Running; no PodSecurity violation event. On violation: EGC-D-1 falls back to A |
| V-6 kpr with klipper | `cilium status`, then `curl -sk https://<node-ip>:443/health` from outside the cluster | `KubeProxyReplacement: True`; `200` |
| V-9 Envoy image trust store at the pin | `kubectl -n register exec <proxy-pod> -- cat /etc/ssl/certs/ca-certificates.crt \| grep -c eMudhra` | `0`; otherwise the proxy image is overridden to the Envoy image the 1.9.3 notes name, through an `EnvoyProxy` resource |
| V-7 intra-namespace port rule enforced | `kubectl -n register exec deploy/register -- wget -qO- --timeout=3 http://irmin:9999/` | times out (new case in `network-isolation.bats`) |
| V-8 encryption posture | `cilium encrypt status`; `kubectl -n register exec deploy/register -- sh -c 'psql "host=postgresql sslmode=disable" -c 1'`; `kubectl -n register exec deploy/register -- sh -c 'psql "host=postgresql sslmode=verify-full sslrootcert=/etc/register/ca.crt" -c 1'`; `grpcurl -plaintext spicedb:50051 list` | `Encryption: Wireguard`; the `disable` connection is refused by `pg_hba.conf` (`hostssl` only); the `verify-full` connection returns `1`; the plaintext gRPC call fails with a TLS handshake error (`encryption.bats`) |
| V-10 OPA listener TLS | `opa run --help` in the OPA image, and the `envoy_ext_authz_grpc` section of the OPA documentation at the pinned version | a TLS setting for the plugin's listener exists, or the EGC-D-6 condition applies |
| V-11 `BackendTLSPolicy` on an ext-auth backend | apply a `BackendTLSPolicy` targeting the resolver Service; `kubectl -n register get backendtlspolicy -o yaml` status; the resolver's log of the handshake | status `Accepted`; the resolver logs a TLS connection from the proxy |
| V-12 `irmin graphql` TLS flag | `docker run --rm local/irmin-prod:3.11-p2 graphql --help` | a certificate option is listed, or the EGC-D-6 Irmin row is confirmed |
| Suite | `mise run test` | exit code 0, strict mode |

## 8. File inventory

Modified:
- `infra/terraform/modules/platform/main.tf`
- `infra/terraform/modules/platform/variables.tf`
- `infra/terraform/envs/local/main.tf`
- `infra/terraform/envs/local/variables.tf`
- `infra/terraform/envs/hetzner/main.tf`
- `infra/terraform/envs/hetzner/variables.tf`
- `infra/terraform/envs/hetzner/cloud-init.yaml` (`disable-kube-proxy: true`)
- `infra/helm/namespaces/values.yaml`
- `infra/helm/namespaces/templates/namespaces.yaml`
- `infra/helm/namespaces/values-infra-no-mesh.yaml` (removed: the no-mesh variant is the only variant)
- `infra/k8s/network-policy/register.yaml`
- `infra/k8s/network-policy/infra.yaml`
- `infra/k8s/network-policy/argocd.yaml`
- `infra/argocd/apps/mesh-policy.yaml` (renamed to `edge-policy.yaml`, same path source)
- `infra/helm/opa/policies/allow.rego` (only if EGC-D-5 requires)
- `mise.toml`
- `tests/run-regression.sh`
- `tests/bats/header-security.bats`, `tests/bats/opa-authz.bats`, `tests/bats/admin-path-deny.bats`, `tests/bats/network-isolation.bats`, `tests/bats/health-probes.bats`, `tests/bats/pod-security.bats`
- `docs/adr/ADR-INFRA-004.md`, `ADR-INFRA-007.md`, `ADR-INFRA-009.md`, `ADR-INFRA-013.md`, `ADR-INFRA-015.md`, `ADR-INFRA-002-appendix.md`
- `docs/GITOPS-OPERATIONS.md`, `docs/SECURITY-FLOW.md`, `docs/THREAT-CATALOG.md`, `docs/TESTING.md`, `docs/START-HERE.md`, `docs/TODO.md`
- `docs/tutorial-paths/platform-local-byhand.md`, `platform-local-terraform.md`, `platform-hetzner-terraform.md`, `gitops-rollout.md`

Created:
- `infra/k8s/gateway/gatewayclass.yaml`, `gateway.yaml`, `httproute-public.yaml`, `httproute-admin.yaml`, `httproute-authenticated.yaml`, `securitypolicy-opa.yaml`
- `infra/k8s/network-policy/envoy-gateway.yaml`
- `tests/conftest/policy/securitypolicy.rego`, `httproute.rego`, `gateway.rego`
- `tests/bats/encryption.bats`
- `docs/adr/ADR-INFRA-018.md`
- `docs/plans/EGC-PHASE-0B-INVENTORY.md`

Deleted:
- `infra/k8s/istio/` (five files)
- `infra/k8s/opa/ext-authz-filter.yaml`
- `tests/conftest/policy/envoyfilter.rego`, `peerauthentication.rego`, `requestauthentication.rego`, `authorizationpolicy.rego`
- `tests/bats/mtls-enforcement.bats`
- `docs/adr/ADR-INFRA-004-appendix.md` (moved to `docs/archive/`)

Sibling repository `register`, named once: `docs/dev/decision-records/ADR-012.md` §1 and §7 are amended there; `docs/dev/TODO.md` receives the task in Phase 0.

## 9. Terminology impact

`docs/GITOPS-OPERATIONS.md` glossary rows "Ambient mode", "ztunnel", "Waypoint proxy" are retired by the ruling; "Envoy" is reworded to name Envoy Gateway as its control plane; a row "Envoy Gateway" and a row "SecurityPolicy" are added. The register repository's `docs/user/TERMINOLOGY.md` defines no infrastructure term and is unaffected.

## 10. Sources outside the repositories

- Envoy Gateway API reference, `ExtAuth` type with `bodyToExtAuth`: https://gateway.envoyproxy.io/docs/api/extension_types/
- Envoy Gateway JWT authentication and claim-to-header: https://gateway.envoyproxy.io/docs/tasks/security/jwt-authentication/
- Envoy Gateway JWT claim authorization: https://gateway.envoyproxy.io/docs/tasks/security/jwt-claim-authorization
- Envoy Gateway external authorization: https://gateway.envoyproxy.io/docs/tasks/security/ext-auth
- Array-claim issue, basis of EGC-D-5: https://github.com/envoyproxy/gateway/issues/3084
- Cilium mutual authentication (beta), not adopted: https://docs.cilium.io/en/latest/network/servicemesh/mutual-authentication/mutual-authentication
- Envoy Gateway release notes used for the version table: https://gateway.envoyproxy.io/news/releases/notes/v1.8.0/ , https://gateway.envoyproxy.io/news/releases/notes/v1.8.6/ , https://gateway.envoyproxy.io/news/releases/notes/v1.9.0/ , https://gateway.envoyproxy.io/news/releases/notes/v1.9.3/
- Envoy Gateway security policy: https://github.com/envoyproxy/gateway/blob/main/SECURITY.md
- Gateway Namespace Mode: https://gateway.envoyproxy.io/docs/tasks/operations/gateway-namespace-mode/
- Advisories reviewed: https://github.com/advisories/GHSA-xrwg-mqj6-6m22 , https://github.com/advisories/GHSA-wcrf-9vrr-854f , https://vulert.com/vuln-db/CVE-2026-53714 , https://github.com/envoyproxy/gateway/issues/8834
- Envoy Gateway backend TLS (`BackendTLSPolicy`), basis of the §3.4 client column: https://gateway.envoyproxy.io/docs/tasks/security/backend-tls/
- opa-envoy-plugin configuration keys, basis of the §3.4 OPA row and V-10: https://github.com/open-policy-agent/opa-envoy-plugin/blob/main/README.md
- Albatross, quoted in PLAN-WSS §5.1: https://github.com/robur-coop/albatross
- Longhorn description and install requirements, quoted in PLAN-WSS WSS-D-4: https://longhorn.io/docs/latest/what-is-longhorn/ , https://longhorn.io/docs/latest/deploy/install/
- Hetzner Cloud Volumes limits, quoted in PLAN-WSS WSS-D-4: https://docs.hetzner.com/cloud/volumes/overview/
- Hetzner Cloud CSI driver: https://github.com/hetznercloud/csi-driver
