# PLAN-EGC — Envoy Gateway cluster: edge enforcement by Envoy Gateway, east-west control by Cilium

**Status:** Draft, awaiting approval. Ruled: EGC-D-1, EGC-D-2, EGC-D-3, EGC-D-4. Open: EGC-D-5, which can be ruled only after check V-2.
**Written:** 2026-11-14
**Replaces:** `docs/archive/plans/ARCHIVE-PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md`. That document holds the options each ruled decision was chosen from. This plan states the rulings and does not repeat the options.
**Order:** this plan is the first of three in this repository. `docs/plans/PLAN-TLS-TRANSPORT-SECURITY.md` follows it and `docs/plans/PLAN-KATA-RUNTIME.md` follows that.
**Decision labels:** `EGC-D-<n>`. The numbers are those of the archived plan, so that a label means the same decision in both. EGC-D-6 of the archived plan is not part of this plan. Its subject is decided in PLAN-TLS.

---

## 1. Goal

The cluster keeps every security property its decision records name, and reaches it with two components in place of four.

**Envoy Gateway** is the Envoy proxy driven by the Envoy Gateway control plane through the Kubernetes Gateway API. It becomes the one place where an HTTP request is inspected. It terminates TLS (Transport Layer Security, the protocol that encrypts a connection and proves the server's identity). It removes identity headers a client sent. It validates the JWT (JSON Web Token, the signed login token Keycloak issues) and copies its claims into headers. It decides which paths need a token. It calls OPA (Open Policy Agent, the policy engine that holds the coarse authorization rule) before forwarding.

**Cilium** is already the CNI (Container Network Interface, the plugin that gives pods their addresses). It becomes the one place where pod-to-pod reachability is enforced, on the real application ports.

Istio's four parts are removed: istiod, istio-cni, ztunnel and the waypoint.

The reason for the change is recorded in ADR-INFRA-004 §2: per-service application-port rules "are not enforceable by Cilium in Ambient mode", because ztunnel carries all pod-to-pod traffic inside one tunnel on port 15008. Removing the tunnel makes each port visible to Cilium. It also removes the probe workaround of ADR-INFRA-004 §4, where every kubelet health probe arrives from the address `169.254.7.127` and needs its own allow rule.

The cluster serves every workspace from one register server and one Irmin store, as today. Separating them per workspace was planned and then dropped. That design is in `docs/archive/plans/ARCHIVE-PLAN-WSS-WORKSPACE-SEPARATION.md`.

## 2. What changes and what does not

Unchanged, and relied on: k3s, Cilium as CNI, cert-manager with its `selfsigned-local` issuer, ArgoCD with its four AppProjects and the Image Updater, Kyverno, OPA with `infra/helm/opa/policies/allow.rego`, Keycloak, SpiceDB, PostgreSQL, the SOPS and age secrets, k3s servicelb as the LoadBalancer implementation, HTTPS only on port 443, the frontend nginx pod with its Accept-header routing (ADR-INFRA-007 §1), and the application's identity contract of the headers `x-user-id`, `x-user-email` and `x-user-roles` (register ADR-012 §5 and §6).

Removed: the four Istio Helm releases in `infra/terraform/modules/platform/main.tf`, the waypoint, every `security.istio.io` and `networking.istio.io` resource under `infra/k8s/istio/`, `infra/k8s/opa/ext-authz-filter.yaml`, the `istio.io/dataplane-mode: ambient` namespace label (`meshEnroll` in `infra/helm/namespaces/values.yaml`), the `istioctl` pin in `mise.toml`, and the allow rules for the tunnel port 15008.

Added: one Envoy Gateway Helm release, one `GatewayClass`, the `Gateway` moved to that class, three `HTTPRoute` objects in place of one, three `SecurityPolicy` objects, one `ClientTrafficPolicy`, one `EnvoyProxy`, NetworkPolicies rewritten on real ports, Cilium values for encryption and for kube-proxy replacement, rewritten conftest policies and BATS suites, one new decision record and amendments to six, and a new tutorial set.

## 3. Design

### 3.1 Request path

```
Internet ──HTTPS 443──▶ Envoy Gateway proxy pod            strip x-user-*, validate JWT, inject claim
                         (namespace register, EGC-D-1)       headers, path authorization, OPA call
                              │ HTTP, pod to pod, port 8080
                              ▼
                         frontend (nginx)                   serves the SPA, proxies API calls by Accept header
                              │ port 8090
                              ▼
                         register ──8080──▶ irmin            one Cilium rule per port
                              ├──5432──▶ postgresql (infra)
                              └──8080──▶ spicedb (infra)

                         Envoy Gateway ──9191──▶ opa         external authorization call
                         Envoy Gateway ──8080──▶ keycloak    fetch of the token signing keys
```

Cilium sees every hop with its real source pod, destination pod and port. The per-service rules already written in `infra/k8s/network-policy/register.yaml` become the enforced controls.

The hops below the proxy are plain HTTP when this plan lands. PLAN-TLS adds TLS to each of them.

### 3.2 Edge resources

The current `AuthorizationPolicy` set in `infra/k8s/istio/authorization-policy.yaml` defines three classes of path. Public: the prefix `/w/`, exactly `/workspaces`, exactly `/health`. Denied: `/admin` and everything under it. Everything else needs a validated token. Envoy Gateway attaches a `SecurityPolicy` to an `HTTPRoute`, so each class becomes one route.

Three facts about Envoy Gateway shape the resources below.

- **One `SecurityPolicy` per route.** When two policies target the same route, Envoy Gateway accepts the older one and marks the other `Conflicted`. Each route therefore carries one policy holding every setting for it. Check V-12.
- **Header removal runs before the route is chosen.** Today the three identity headers are removed before any filter runs. A `RequestHeaderModifier` on a route is not known to run that early, so the removal is a `ClientTrafficPolicy` on the Gateway, whose `earlyRequestHeaders` setting acts before routing. Check V-10.
- **The external-authorization filter is moved behind the token filter.** Envoy Gateway's default order runs external authorization before JWT validation. OPA would then receive no `x-user-roles` header and deny. An `EnvoyProxy` resource places it after the authorization filter. Check V-11.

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
# infra/k8s/gateway/gateway.yaml  (replaces the Gateway in infra/k8s/istio/ingress-gateway.yaml)
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: register-ingress
  namespace: register
spec:
  gatewayClassName: eg
  infrastructure:
    parametersRef:                   # the EnvoyProxy below, which sets the filter order
      group: gateway.envoyproxy.io
      kind: EnvoyProxy
      name: register-proxy
  listeners:
    - name: https
      port: 443                      # ADR-INFRA-013 §2: HTTPS only, no listener on 80
      protocol: HTTPS
      allowedRoutes:
        namespaces: { from: Same }
      tls:
        mode: Terminate
        certificateRefs:
          - name: register-ingress-tls   # the Secret of the Certificate below
```

```yaml
# infra/k8s/gateway/certificate.yaml  (new; the Certificate moves here unchanged from
# infra/k8s/istio/ingress-gateway.yaml, which phase 2 deletes)
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: register-ingress-tls
  namespace: register
spec:
  secretName: register-ingress-tls
  issuerRef: { name: selfsigned-local, kind: ClusterIssuer }
  commonName: localhost
  dnsNames: [localhost, register.local]
```

```yaml
# infra/k8s/gateway/clienttrafficpolicy.yaml  (new; replaces infra/k8s/istio/envoy-filter-strip-headers.yaml)
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: ClientTrafficPolicy
metadata:
  name: register-strip-identity-headers
  namespace: register
spec:
  targetRefs:
    - { group: gateway.networking.k8s.io, kind: Gateway, name: register-ingress }
  headers:
    earlyRequestHeaders:
      remove: [x-user-id, x-user-email, x-user-roles]   # register ADR-012 §6
```

```yaml
# infra/k8s/gateway/envoyproxy.yaml  (new)
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: register-proxy
  namespace: register
spec:
  filterOrder:
    - name: envoy.filters.http.ext_authz     # OPA runs after the token is validated and the
      after: envoy.filters.http.rbac         # authorization rule has passed, as at the waypoint today
```

If the pinned version does not accept an `EnvoyProxy` referenced from a Gateway, the same resource is referenced from the `GatewayClass` and lives in `envoy-gateway-system`.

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
      backendRefs: [{ name: frontend, port: 8080 }]
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: register-public
  namespace: register
  annotations:
    register-infra/issuer-sync: "http://keycloak.infra.svc.cluster.local/realms/register"  # ADR-INFRA-001 §2
spec:
  targetRefs:
    - { group: gateway.networking.k8s.io, kind: HTTPRoute, name: register-public }
  jwt:
    optional: true                 # no token is accepted; a token that is present must be valid.
                                   # Today's RequestAuthentication behaves the same on these paths,
                                   # and the identity modes need x-user-id on /w/ and /workspaces.
    providers:
      - name: keycloak
        issuer: "http://keycloak.infra.svc.cluster.local/realms/register"
        audiences: ["register-api"]
        remoteJWKS:
          uri: "http://keycloak.infra.svc.cluster.local/realms/register/protocol/openid-connect/certs"
        claimToHeaders:
          - { claim: sub,                header: x-user-id }
          - { claim: email,              header: x-user-email }
          - { claim: realm_access.roles, header: x-user-roles }
  extAuth:
    grpc:
      backendRefs: [{ name: opa, port: 9191 }]      # grpcPort in infra/helm/opa/values.yaml
    timeout: 100ms                                  # the 0.1s of today's ext-authz-filter.yaml
    # failOpen: false means OPA unavailability → 403, not allow.
    # Consequence: OPA must have ≥2 replicas + PDB (ADR-INFRA-002).
    failOpen: false
    bodyToExtAuth:
      maxRequestBytes: 8192                         # the with_request_body size of today's filter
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
    defaultAction: Deny            # no rules, so every request to these paths gets 403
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
      backendRefs: [{ name: frontend, port: 8080 }]
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: register-authenticated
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
          - { claim: realm_access.roles, header: x-user-roles }   # an array claim, see check V-2
  authorization:
    defaultAction: Deny
    rules:
      - name: any-authenticated
        action: Allow
        principal:
          jwt:
            provider: keycloak
            scopes: []            # a validated token is the whole condition, as requestPrincipals: ["*"] is today
  extAuth:                        # the same OPA call as on the public route; replaces infra/k8s/opa/ext-authz-filter.yaml
    grpc:
      backendRefs: [{ name: opa, port: 9191 }]
    timeout: 100ms
    # failOpen: false means OPA unavailability → 403, not allow.
    # Consequence: OPA must have ≥2 replicas + PDB (ADR-INFRA-002).
    failOpen: false
    bodyToExtAuth:
      maxRequestBytes: 8192
```

The token settings appear in two policies, because a route takes one policy and two routes need them. Both carry the `issuer-sync` annotation of ADR-INFRA-001 §2.

With the three resources above, a request runs in this order: identity headers removed, route chosen, JWT validated and claims injected, authorization, external authorization, upstream. That is the chain ADR-INFRA-009 §1 lists for the waypoint. The Rego in `allow.rego` reads `x-user-roles` and is unchanged, subject to check V-2.

Three behaviours of today's filters are not yet known for Envoy Gateway, and each has a check. The application must not receive the raw token (register ADR-012 §6), check V-14. Today's filter forwards a truncated body to OPA when the body exceeds 8192 bytes, and whether Envoy Gateway truncates or refuses is check V-15. A valid token on a public path must still yield the identity headers, check V-13.

### 3.3 East-west: Cilium

The Cilium chart values in `infra/terraform/modules/platform/main.tf` become:

```hcl
set { name = "cni.exclusive"          value = "true"  }   # no second CNI plugin remains
set { name = "encryption.enabled"     value = "true"  }   # EGC-D-3
set { name = "encryption.type"        value = "wireguard" }
set { name = "kubeProxyReplacement"   value = "true"  }   # EGC-D-2
set { name = "k8sServiceHost"         value = var.k8s_api_host }  # needed with kube-proxy replacement: Cilium must reach the API server without a ClusterIP
set { name = "k8sServicePort"         value = "6443"  }   # the k3s API server port
set { name = "bpf.masquerade"         value = "true"  }   # EGC-D-2
set { name = "operator.replicas"      value = "1"     }
```

With kube-proxy replacement on, k3s starts without kube-proxy. `--disable-kube-proxy` joins the `--k3s-arg` list in `infra/terraform/envs/local/main.tf`. `disable-kube-proxy: true` joins `/etc/rancher/k3s/config.yaml` in `infra/terraform/envs/hetzner/cloud-init.yaml`. k3s servicelb stays, and check V-6 runs it against the new datapath.

NetworkPolicies in `infra/k8s/network-policy/register.yaml`:

- Kept: `default-deny-all`, `allow-egress-dns`.
- Kept and now enforced: `allow-egress-register-to-irmin`, `allow-ingress-irmin-from-register`, `allow-egress-frontend-to-register`, `allow-egress-postgres`, `allow-egress-keycloak`, `allow-egress-spicedb`.
- Removed: `allow-hbone-intra-namespace`, `allow-ingress-from-waypoint`, `allow-ingress-opa-from-waypoint`, `allow-egress-waypoint-to-opa`, `allow-egress-waypoint-to-register`, `allow-egress-waypoint-to-istiod`, `allow-egress-ingress-gateway-to-istiod`, `allow-ingress-frontend-from-waypoint`.
- Removed, subject to check V-4: the three `allow-ingress-*-healthcheck` CiliumNetworkPolicies, whose source `169.254.7.127/32` was ztunnel's rewritten probe address.
- Added, written for EGC-D-1 as ruled, with the proxy pods in `register`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-ingress-frontend-from-gateway, namespace: register }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: frontend } }
  ingress:
    - from: [{ podSelector: { matchLabels: { gateway.envoyproxy.io/owning-gateway-name: register-ingress } } }]
      ports: [{ protocol: TCP, port: 8080 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-ingress-opa-from-gateway, namespace: register }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: opa } }
  ingress:
    - from: [{ podSelector: { matchLabels: { gateway.envoyproxy.io/owning-gateway-name: register-ingress } } }]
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

The `world → 443` CiliumNetworkPolicy of ADR-INFRA-013 §3 selects the proxy pods by the owning-gateway label.

`default-deny-all` in `register` denies egress too, so the proxy pods need each destination named. They have four: the frontend, OPA, Keycloak for the signing keys, and their own controller, which sends them their configuration.

```yaml
# infra/k8s/network-policy/envoy-gateway.yaml  (new)
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-egress-gateway, namespace: register }
spec:
  podSelector: { matchLabels: { gateway.envoyproxy.io/owning-gateway-name: register-ingress } }
  policyTypes: [Egress]
  egress:
    - to: [{ podSelector: { matchLabels: { app.kubernetes.io/name: frontend } } }]
      ports: [{ protocol: TCP, port: 8080 }]
    - to: [{ podSelector: { matchLabels: { app.kubernetes.io/name: opa } } }]
      ports: [{ protocol: TCP, port: 9191 }]
    - to:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: infra } }
          podSelector: { matchLabels: { app.kubernetes.io/name: keycloak } }
      ports: [{ protocol: TCP, port: 8080 }]
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: envoy-gateway-system } } }]
      ports: [{ protocol: TCP, port: 18000 }]   # Envoy Gateway's configuration port; read from its Service in check V-16
```

The `envoy-gateway-system` namespace gets no policy from this plan. No policy selects the controller pod, so it accepts the proxy's connection, as the pods of `cert-manager` and `kube-system` accept theirs today.

If check V-5 fails and EGC-D-1 falls back, the three `from` clauses above gain a `namespaceSelector` for `envoy-gateway-system`, and `allow-egress-gateway` moves to that namespace.

NetworkPolicies in `infra/k8s/network-policy/infra.yaml`:

- Kept: `default-deny-all`, `allow-egress-dns`.
- Kept and now enforced: `allow-ingress-postgres-from-register`, `allow-ingress-keycloak-from-register`, `allow-ingress-postgres-from-keycloak`, `allow-egress-keycloak-to-postgres`, `allow-ingress-from-argocd`, `allow-ingress-spicedb-from-register`, `allow-egress-spicedb-to-postgres`.
- Removed: `allow-hbone-intra-namespace`, `allow-hbone-from-register`, and `allow-ingress-keycloak-from-istio-system`, which admitted istiod's fetch of the signing keys.
- Removed, subject to check V-4: `allow-ingress-keycloak-healthcheck`, `allow-ingress-spicedb-healthcheck`.
- Added: `allow-ingress-keycloak-from-gateway`, the ingress side of the Keycloak rule above. It admits the proxy pods of the `register` namespace to Keycloak on 8080.

NetworkPolicies in `infra/k8s/network-policy/argocd.yaml`:

- Kept: `default-deny-ingress`.
- Removed: `allow-hbone-intra-namespace`.
- Removed, subject to check V-4: `allow-ingress-kubelet-healthcheck`.
- Added: `allow-ingress-intra-namespace`, which admits pods of the `argocd` namespace to each other on every port. Today the tunnel rule admits the same pods to each other, and the tunnel hides the port. This is that rule carried over. Rules per ArgoCD port are not part of this plan.

### 3.4 Encryption when this plan lands

Removing ztunnel removes the encryption it gave to every pod-to-pod connection. EGC-D-3 rules what replaces it, in two layers.

This plan installs the first layer: Cilium WireGuard, which encrypts traffic between nodes. It does not encrypt between two pods on one node.

PLAN-TLS installs the second layer: TLS on each connection, with certificates checked by the endpoints themselves.

Between the two plans the database, SpiceDB and ArgoCD connections are plain on a single node. The local k3d cluster is a single node. A constraint I derived from that, which is mine and not a ruling: no environment other than local k3d is brought up between this plan and PLAN-TLS. `docs/THREAT-CATALOG.md` findings H3 and M5 are reworded in phase 6 to say so.

### 3.5 Platform install

In `infra/terraform/modules/platform/main.tf` the releases `istio_base`, `istio_cni`, `ztunnel` and `istiod` are deleted and one is added:

```hcl
resource "helm_release" "envoy_gateway" {
  depends_on       = [helm_release.cilium]
  name             = "eg"
  repository       = "oci://docker.io/envoyproxy"     # the vendor's own OCI registry, ADR-INFRA-012 §2
  chart            = "gateway-helm"
  version          = var.envoy_gateway_version          # exact pin, ADR-INFRA-012 §3
  namespace        = "envoy-gateway-system"
  create_namespace = true
}
```

`var.envoy_gateway_version` is added to `variables.tf` of the module and of both environments. `istioctl` leaves `mise.toml`. No new command-line tool is needed, because ArgoCD applies every Envoy Gateway resource from `infra/k8s/`.

**Version.** The chart installs CRDs and ClusterRoles, so it is tier T1 under ADR-INFRA-012 §1. §4 of that record sets 90 days for a new adoption and 14 days for a patch. §4 counts the 90 days from the first release of the minor line and the 14 days from the patch's own release.

| Line | First release | Latest patch | Review state |
|---|---|---|---|
| 1.8 | 2026-05-12 | 1.8.6, 2026-10-26 | reviewed 2026-11-09, both rules met |
| 1.9 | 2026-08-14 | 1.9.3, 2026-10-26 | meets both rules from 2026-11-12, not reviewed |

Pin: **`v1.8.6`**, the reviewed version. Moving to 1.9 later is a minor update under the 30-day rule. The approval record for `variables.tf`:

```
# Vendor: Envoy proxy / CNCF — https://github.com/envoyproxy/gateway
# Security disclosure: SECURITY.md — envoy-gateway-security@googlegroups.com
# Pinned: v1.8.6 (chart oci://docker.io/envoyproxy/gateway-helm)
# Cooldown elapsed: line 1.8 released 2026-05-12 (≥ 90 days, T1 new adoption); patch 1.8.6 released 2026-10-26 (≥ 14 days, T1 patch)
# Approved: ADR-INFRA-012. Reviewed: 2026-11-09
```

The supply-chain review of 2026-11-09 is in the archived plan's §3.5. Its one open point is check V-9 here: whether the Envoy image of 1.8.6 trusts the compromised eMudhra intermediate certificate authorities that the 1.9.3 release notes warn about.

The `envoy-gateway-system` namespace is added to `infra/helm/namespaces/values.yaml` with `podSecurity.enforce: restricted`. `meshEnroll` is removed from every entry and from `templates/namespaces.yaml`.

### 3.6 Where the proxy pods run

By default Envoy Gateway runs the proxy Deployment for every Gateway in its controller's namespace. Gateway Namespace Mode (`config.envoyGateway.provider.kubernetes.deploy.type: GatewayNamespace`) runs it in the Gateway's own namespace. The mode exists on the 1.8 line. With an explicit list of watched namespaces the controller gets a namespace-scoped Role in each one. EGC-D-1 rules this mode with the list `[register]`.

## 4. Phases

Each phase ends with a fresh local bring-up from Terraform and a green run of the suites that phase and the earlier ones name. A suite is rewritten in the phase that changes its subject, so no phase closes on a suite that still asserts Istio. There is no in-place migration. The current cluster is inventoried, torn down and recreated. Hetzner is not provisioned.

| Phase | Work | Done when |
|---|---|---|
| 0a | Write ADR-INFRA-018 (§5). Amend the records §5 lists. Update `.github/skills/infra-adr-constraints/SKILL.md` for each of them, and the four other infra skills that name mesh resources. Write `docs/plans/EGC-TEST-DISPOSITION.md` (new): one row for each rule in the four conftest policies this plan deletes and for each test in the BATS suites it deletes or rewrites, marked kept, moved to a named new test, or retired with its reason. Present that document and the AppProject whitelist change of phase 2 for approval. They are decision triggers 8 and 1 of the working protocol. Record the amendment of register's ADR-012 as a task in `register/docs/dev/TODO.md`. | records merged; the disposition and the whitelist change approved |
| 0b | Inventory the current cluster and remove it. Record `k3d cluster list`, `helm list -A`, `kubectl get ns`, `kubectl get crd \| grep -E 'istio\|gateway'`, `kubectl -n argocd get applications` and `terraform -chdir=infra/terraform/envs/local state list` in `docs/plans/EGC-PHASE-0B-INVENTORY.md` (new). Then `terraform -chdir=infra/terraform/envs/local destroy`, `k3d cluster delete` and `k3d registry delete` for what Terraform did not own, and `docker volume ls` for leftover volumes. | `k3d cluster list` is empty, `docker ps` shows no k3d container, the Terraform state is empty |
| 1 | Platform: the Terraform module per §3.5 and §3.3, k3s without kube-proxy in both environments, `mise.toml` without istioctl, the namespaces chart without `meshEnroll`. `mtls-enforcement.bats` is replaced by `encryption.bats`, which asserts WireGuard here and is extended by PLAN-TLS. This is the first apply of `infra/terraform/envs/local`: the directory holds no state, and the current cluster was built by hand. | `mise run tf:apply local` succeeds; `cilium status` reports `KubeProxyReplacement: True` and `Encryption: Wireguard`; V-6 and V-8 pass; `encryption.bats` green |
| 2 | Edge: the manifests of §3.2 under `infra/k8s/gateway/`; `infra/k8s/istio/` and `infra/k8s/opa/ext-authz-filter.yaml` deleted. The AppProject whitelists as approved in phase 0a: the Istio kinds and the `istio-system` destination leave, `SecurityPolicy`, `ClientTrafficPolicy` and `EnvoyProxy` join the namespace list, and `GatewayClass` joins the cluster list. Conftest policies for `SecurityPolicy`, `HTTPRoute` and `Gateway` replace `envoyfilter.rego`, `peerauthentication.rego`, `requestauthentication.rego` and `authorizationpolicy.rego`. `header-security.bats`, `opa-authz.bats`, `admin-path-deny.bats` and `pod-security.bats` are pointed at the new edge. | V-1, V-2, V-3, V-5, V-9 and V-10 to V-15 pass; EGC-D-5 is ruled; those four suites and `mise run test:static` green |
| 3 | East-west: the NetworkPolicies of §3.3 in `register.yaml`, `infra.yaml`, `argocd.yaml` and `envoy-gateway.yaml`. `network-isolation.bats` and `health-probes.bats` are rewritten. `ciliumnetworkpolicy.rego` loses its two rules on the probe address and selects the front door by the owning-gateway label. | V-4, V-7 and V-16 pass; those two suites and `mise run test:static` green |
| 4 | OPA and SpiceDB: `allow.rego` changed only if EGC-D-5 requires it; EGC-D-4 implemented. | `tests/opa/allow_test.rego` green; `spicedb*.bats` green |
| 5 | The whole suite in strict mode. `tests/run-regression.sh` without its Istio steps. Every row of `EGC-TEST-DISPOSITION.md` is checked against the suites as they now stand. | `mise run test` green in strict mode |
| 6 | Documentation: the tutorial set rewritten to the `doc-writing-style` rules; the glossary rows of `GITOPS-OPERATIONS.md` replaced; `SECURITY-FLOW.md`, `THREAT-CATALOG.md`, `TESTING.md` and `START-HERE.md` rewritten; the Istio-era documents moved to `docs/archive/`. | a reader following `START-HERE.md` reaches the end state of §1 on k3d with no reference to Istio |

## 5. Decision-record alignment

| Record | Effect |
|---|---|
| ADR-INFRA-018 (new, this plan) | Edge enforcement by Envoy Gateway. East-west control by Cilium on application ports. WireGuard between nodes. The request path of §3.1. |
| ADR-INFRA-004 | §1 three-layer table, §2 tunnel-port rule, §3 waypoint, §4 PeerAuthentication and the probe address: superseded by ADR-INFRA-018, each marked where it sits. §5 DNS egress stands. The appendix is archived. |
| ADR-INFRA-007 | §2 names Envoy Gateway in place of the Istio Gateway. §3's AuthorizationPolicy exception becomes the `register-public` route. §1 and §4 stand. |
| ADR-INFRA-009 | §1's chain moves from the waypoint to Envoy Gateway's `SecurityPolicy`. §2 and §3 stand. |
| ADR-INFRA-013 | §1 "k3s kube-proxy is kept" and the rejected alternative of kube-proxy replacement are superseded by EGC-D-2. §3's rule selects the proxy pods of EGC-D-1. §2 stands. |
| ADR-INFRA-015 | Per EGC-D-4: §1 stands, §2 and §3 are retired, and a new section records the accepted residual. |
| ADR-INFRA-002 appendix | The OPA call comes from Envoy Gateway. The fail-closed and replica rules stand. |
| ADR-INFRA-012 | The rule stands. §4 states how a new adoption's period is counted, ruled 2026-11-15, and the pin of §3.5 meets it. The §7 registry gains a row for `envoyproxy/gateway-helm` with the approval record of §3.5 and loses the Istio row. Its toolchain row loses `istioctl`. |
| ADR-INFRA-016 | The rule stands. The scope sentence of §1 and the platform-chart table of §2 name Envoy Gateway in place of Istio. |
| ADR-INFRA-017 | The rule stands. The tool list in its context loses `istioctl`. |
| ADR-INFRA-001, 002, 003, 005, 008, 010, 014 | The rules stand. Each has passages that name an Istio resource, the tunnel, or the `mesh-policy` Application, and those passages are reworded: the file path in 001's implementation table, the example policy in 002, the project table in 003, the example manifests in 005, the waypoint context and §5 of 008, the port note in 010, the paths and the Application name in 014. |
| ADR-INFRA-006, 011 | Compliant, no change. |
| register ADR-012, in the sibling repository `register` | §1 names Istio ambient and §7 names the waypoint. The amendment is register's work, recorded once by phase 0a. |

Passages the plan contradicts, each resolved by the amendment above. ADR-INFRA-004 §3: "A waypoint proxy must be deployed in the register namespace in every environment". ADR-INFRA-013, alternatives: "Keep kube-proxy; do not enable kpr". ADR-INFRA-015 §2: "evaluated against the caller's mTLS-verified SPIFFE identity, never the bearer token". `docs/THREAT-CATALOG.md`: "All namespaces with `istio.io/dataplane-mode: ambient` MUST have the Istio ambient mesh active".

The `infra-adr-constraints` skill restates rules from ADR-INFRA-004, 007, 009, 013 and 015 that this plan retires. Its boundary table, its positive invariants, its negative constraints and its interaction rows `005 × 004` and `007 × 004 × 012` are rewritten in phase 0a.

## 6. Decisions

**EGC-D-1 — ruled: the proxy pods run in the `register` namespace.** Gateway Namespace Mode with the watched-namespace list `[register]`. The ruling is conditional on check V-5. If the proxy pod violates the `restricted` Pod Security level, the fallback is applied in phase 2 without a new ruling: the deploy type returns to the default and the policy files move to `envoy-gateway-system`.

**EGC-D-2 — ruled: Cilium replaces kube-proxy in this plan.** kube-proxy replacement and eBPF masquerade are on, and k3s starts without kube-proxy in both environments. The reason: a datapath changed after the edge is verified could change the edge's behaviour.

**EGC-D-3 — ruled: WireGuard between nodes, and TLS on each connection.** This plan installs WireGuard. PLAN-TLS installs the per-connection TLS. The reason for both layers: WireGuard exists only while Cilium is the network layer, and a later change of runtime would remove it with no error. TLS checked by the endpoints does not depend on the network layer, and an endpoint that stops offering it makes the connection fail. On 2026-11-14 the user widened the second layer from server certificates to mutual TLS wherever the software supports it. That scope is TLS-D-1 in PLAN-TLS.

**EGC-D-4 — ruled: SpiceDB keys stay separate per caller, and the write gate is retired.** ADR-INFRA-015 §1 stands. Its gate on `WriteRelationships`, keyed on the caller's mesh identity, has no identity to key on once the mesh is gone. Cilium admits SpiceDB only from the register pod and the runner. The accepted residual: a compromised register server may write any relation type. "One SpiceDB per tenant" stays the recorded boundary for tenants. It needs a tenant concept in register's model, and no plan in either repository holds it today. The exit criterion L2.0 in register's `docs/dev/plans/IMPLEMENTATION-PLAN.md` is reworded there to stop claiming scoping by credential.

**EGC-D-5 — open: the format of the roles header.**
The claim `realm_access.roles` is an array. `allow.rego` parses the header `x-user-roles` as a JSON array. Whether Envoy Gateway writes an array claim as a JSON array string is unverified, and check V-2 settles it. If it does, there is nothing to decide. If it does not, the options are to change `allow.rego` to the form Envoy Gateway writes, or to map the roles to a single-valued claim in the Keycloak realm (`infra/helm/keycloak/realms/*.json`). The options are weighed when the emitted form is known.

## 7. Verification

| Check | Command | Expected |
|---|---|---|
| V-1 forged header removed | `curl -sk https://localhost:8443/workspaces -H 'x-user-id: 00000000-0000-0000-0000-000000000001' -o /dev/null -w '%{http_code}'`, then the register access log | register logs no `x-user-id` (`header-security.bats`) |
| V-2 shape of the roles claim | a token with roles `[analyst]`; `kubectl -n register logs deploy/opa` for `x-user-roles` | a JSON array string that `allow.rego` parses; otherwise EGC-D-5 |
| V-3 no token on a protected route | `curl -sk https://localhost:8443/api/anything -o /dev/null -w '%{http_code}'` | `401` |
| V-4 kubelet probes under default-deny | `kubectl -n register get pods` after the healthcheck CiliumNetworkPolicies are deleted | all Ready; if not, a `fromEntities: [host]` rule is added and §3.3 updated |
| V-5 proxy pod under `restricted` | `kubectl -n register get pods -l gateway.envoyproxy.io/owning-gateway-name=register-ingress`; `kubectl -n register get events --field-selector reason=FailedCreate` | pod Running, no PodSecurity event; otherwise the EGC-D-1 fallback |
| V-6 kube-proxy replacement with servicelb | `cilium status`; `curl -sk https://<node-ip>:443/health` from outside the cluster | `KubeProxyReplacement: True`; `200` |
| V-7 port rule enforced inside the namespace | `kubectl -n register exec deploy/register -- wget -qO- --timeout=3 http://irmin:9999/` | times out (new case in `network-isolation.bats`) |
| V-8 WireGuard | `cilium encrypt status` | `Encryption: Wireguard` (`encryption.bats`) |
| V-9 trust store of the Envoy image | `kubectl -n register exec <proxy-pod> -- cat /etc/ssl/certs/ca-certificates.crt \| grep -c eMudhra` | `0`; otherwise the proxy image is overridden through an `EnvoyProxy` resource to the image the 1.9.3 notes name |
| V-10 identity headers removed before any filter | `curl -sk https://localhost:8443/health -H 'x-user-roles: ["team_admin"]'`, then `kubectl -n register logs deploy/opa` for that request | the decision log's input carries no `x-user-roles` |
| V-11 OPA runs after the token filter | a token with roles `[analyst]` on a protected `GET`; the OPA decision log for that request | `200`, and the input carries `x-user-roles`. A `403` with no roles in the input means the filter order did not apply |
| V-12 one policy per route | `kubectl -n register get securitypolicy -o yaml`, the `status` of each | every policy `Accepted`, none `Conflicted` |
| V-13 identity on a public path | `POST /workspaces` three times: with a valid token, with a tampered token, with none; the echo endpoint for the first | the first reaches the application with `x-user-id` equal to the token's `sub`; the second is `401`; the third reaches the application with no `x-user-id` |
| V-14 the raw token stops at the proxy | the echo endpoint with a valid token | no `authorization` header reaches the application; if one does, it is presented before phase 2 closes |
| V-15 a body above 8192 bytes | a 16 KB `POST` with a valid token on a protected route | not `413`; if it is, it is presented before phase 2 closes |
| V-16 the proxy under default-deny | `kubectl -n register get gateway register-ingress -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}'`; `kubectl -n envoy-gateway-system get svc` | `True`; the configuration port listed is the 18000 of `allow-egress-gateway` |
| Suite | `mise run test` | exit code 0, strict mode |

## 8. File inventory

Modified:
- `infra/terraform/modules/platform/main.tf`
- `infra/terraform/modules/platform/variables.tf`
- `infra/terraform/envs/local/main.tf`
- `infra/terraform/envs/local/variables.tf`
- `infra/terraform/envs/hetzner/main.tf`
- `infra/terraform/envs/hetzner/variables.tf`
- `infra/terraform/envs/hetzner/cloud-init.yaml`
- `infra/helm/namespaces/values.yaml`
- `infra/helm/namespaces/templates/namespaces.yaml`
- `infra/k8s/network-policy/register.yaml`
- `infra/k8s/network-policy/infra.yaml`
- `infra/k8s/network-policy/argocd.yaml`
- `infra/argocd/apps/mesh-policy.yaml` (renamed to `edge-policy.yaml`)
- `infra/helm/opa/policies/allow.rego` (only if EGC-D-5 requires it)
- `mise.toml`
- `tests/run-regression.sh`
- `tests/bats/header-security.bats`
- `tests/bats/opa-authz.bats`
- `tests/bats/admin-path-deny.bats`
- `tests/bats/network-isolation.bats`
- `tests/bats/health-probes.bats`
- `tests/bats/pod-security.bats`
- `docs/adr/ADR-INFRA-004.md`
- `docs/adr/ADR-INFRA-007.md`
- `docs/adr/ADR-INFRA-009.md`
- `docs/adr/ADR-INFRA-013.md`
- `docs/adr/ADR-INFRA-015.md`
- `docs/adr/ADR-INFRA-002-appendix.md`
- `.github/skills/infra-adr-constraints/SKILL.md`
- `.github/skills/infra-working-protocol/SKILL.md` (its review checklist names the tunnel-port rule and the waypoint)
- `docs/GITOPS-OPERATIONS.md`
- `docs/SECURITY-FLOW.md`
- `docs/THREAT-CATALOG.md`
- `docs/TESTING.md`
- `docs/START-HERE.md`
- `docs/TODO.md`
- `docs/tutorial-paths/platform-local-byhand.md`
- `docs/tutorial-paths/platform-local-terraform.md`
- `docs/tutorial-paths/platform-hetzner-terraform.md`
- `docs/tutorial-paths/gitops-rollout.md`

Created:
- `infra/k8s/gateway/gatewayclass.yaml`
- `infra/k8s/gateway/gateway.yaml`
- `infra/k8s/gateway/httproute-public.yaml`
- `infra/k8s/gateway/httproute-admin.yaml`
- `infra/k8s/gateway/httproute-authenticated.yaml`
- `infra/k8s/gateway/securitypolicy-opa.yaml`
- `infra/k8s/network-policy/envoy-gateway.yaml`
- `tests/conftest/policy/securitypolicy.rego`
- `tests/conftest/policy/httproute.rego`
- `tests/conftest/policy/gateway.rego`
- `tests/bats/encryption.bats`
- `docs/adr/ADR-INFRA-018.md`
- `docs/plans/EGC-PHASE-0B-INVENTORY.md`

Deleted:
- `infra/k8s/istio/` (five files)
- `infra/k8s/opa/ext-authz-filter.yaml`
- `infra/helm/namespaces/values-infra-no-mesh.yaml`
- `tests/conftest/policy/envoyfilter.rego`
- `tests/conftest/policy/peerauthentication.rego`
- `tests/conftest/policy/requestauthentication.rego`
- `tests/conftest/policy/authorizationpolicy.rego`
- `tests/bats/mtls-enforcement.bats`
- `docs/adr/ADR-INFRA-004-appendix.md` (moved to `docs/archive/`)

Sibling repository `register`, named once: `docs/dev/decision-records/ADR-012.md` §1 and §7 are amended there, and `docs/dev/TODO.md` receives the task in phase 0a.

## 9. Terminology impact

The glossary rows "Ambient mode", "ztunnel" and "Waypoint proxy" in `docs/GITOPS-OPERATIONS.md` are retired. "Envoy" is reworded to name Envoy Gateway as its control plane. Rows "Envoy Gateway" and "SecurityPolicy" are added. Register's `docs/user/TERMINOLOGY.md` defines no infrastructure term and is unaffected.

## 10. Sources outside the repositories

- Envoy Gateway API reference, the `ExtAuth` type with `bodyToExtAuth`: https://gateway.envoyproxy.io/docs/api/extension_types/
- Envoy Gateway JWT authentication and claim-to-header: https://gateway.envoyproxy.io/docs/tasks/security/jwt-authentication/
- Envoy Gateway JWT claim authorization: https://gateway.envoyproxy.io/docs/tasks/security/jwt-claim-authorization
- Envoy Gateway external authorization: https://gateway.envoyproxy.io/docs/tasks/security/ext-auth
- The array-claim issue behind EGC-D-5: https://github.com/envoyproxy/gateway/issues/3084
- Gateway Namespace Mode: https://gateway.envoyproxy.io/docs/tasks/operations/gateway-namespace-mode/
- Envoy Gateway release notes used for the version table: https://gateway.envoyproxy.io/news/releases/notes/v1.8.0/ , https://gateway.envoyproxy.io/news/releases/notes/v1.8.6/ , https://gateway.envoyproxy.io/news/releases/notes/v1.9.0/ , https://gateway.envoyproxy.io/news/releases/notes/v1.9.3/
- Envoy Gateway security policy: https://github.com/envoyproxy/gateway/blob/main/SECURITY.md
