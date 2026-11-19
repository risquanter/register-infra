# PLAN-EGC — Envoy Gateway cluster: edge enforcement by Envoy Gateway, east-west control by Cilium

**Status:** Approved 2026-11-17. Phases 0a, 0b and 1 done; phase 2 next. Ruled: EGC-D-1, EGC-D-2, EGC-D-3, EGC-D-4, EGC-D-7, EGC-D-8, EGC-D-9, EGC-D-10, EGC-D-11, EGC-D-12, EGC-D-13, EGC-D-14, EGC-D-15, EGC-D-16, EGC-D-17, EGC-D-18, EGC-D-19, EGC-D-20. Open: EGC-D-5, which can be ruled only after check V-2. Phase 0a's two approvals, the test disposition and the AppProject whitelist change, were given on 2026-11-17.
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

The cluster serves every workspace from one register server and one Irmin store, as today. Separating them per workspace was planned and then dropped. That design is in `docs/archive/plans/ARCHIVE-PLAN-WSS-WORKSPACE-SEPARATION.md`. A smaller arrangement, one Irmin store per register instance, is recorded in §3.11 and is not built by this plan.

## 2. What changes and what does not

Unchanged, and relied on: k3s, Cilium as CNI, cert-manager with its `selfsigned-local` issuer, ArgoCD with its `platform`, `infra` and `app` AppProjects and the Image Updater, OPA with `infra/helm/opa/policies/allow.rego`, Keycloak, SpiceDB, PostgreSQL, the SOPS and age secrets, k3s servicelb as the LoadBalancer implementation, HTTPS only on port 443, the frontend nginx pod and its image, and the application's identity contract of the headers `x-user-id`, `x-user-email` and `x-user-roles` (register ADR-012 §5 and §6).

Removed: the four Istio Helm releases in `infra/terraform/modules/platform/main.tf`, the waypoint, every `security.istio.io` and `networking.istio.io` resource under `infra/k8s/istio/`, `infra/k8s/opa/ext-authz-filter.yaml`, the `istio.io/dataplane-mode: ambient` namespace label (`meshEnroll` in `infra/helm/namespaces/values.yaml`), the `istioctl` pin in `mise.toml`, and the allow rules for the tunnel port 15008. Kyverno is removed by EGC-D-7: its Application `infra/argocd/apps/kyverno.yaml`, its AppProject `infra/argocd/projects/kyverno.yaml`, its namespace in `infra/helm/namespaces/values.yaml`, the `inject-seccomp-profile` ClusterPolicy and its conftest policy `kyvernopolicy.rego`. ADR-INFRA-008 moves to `docs/archive/`.

Added: one Envoy Gateway Helm release, one `GatewayClass`, the `Gateway` moved to that class, three `HTTPRoute` objects in place of one, whose rules send API calls to the register server and everything else to the frontend (EGC-D-9), three `SecurityPolicy` objects, one `ClientTrafficPolicy`, one `EnvoyProxy` with an access-log format that omits the path, the `opa-system` namespace with OPA and one `ReferenceGrant` (EGC-D-10), NetworkPolicies rewritten on real ports, Cilium values for encryption and for kube-proxy replacement, workspace records in PostgreSQL with a local chart that creates register's database (EGC-D-8), rewritten conftest policies and BATS suites, one new decision record and amendments to the others, and a new tutorial set.

## 3. Design

### 3.1 Request path

```
Internet ──HTTPS 443──▶ Envoy Gateway proxy pod            strip x-user-*, validate JWT, inject claim
                         (namespace register, EGC-D-1)       headers, path authorization, OPA call
                              │                       │
                              │ 8080                  │ 8090: /w/ without text/html in Accept,
                              │ files and             │ /workspaces, /distribution, /health, /docs
                              │ browser navigation    │ (EGC-D-9)
                              ▼                       ▼
                         frontend (nginx)        register ──8080──▶ irmin            one Cilium rule per port
                                                      ├──5432──▶ postgresql (infra)   workspace records (EGC-D-8)
                                                      └──8080──▶ spicedb (infra)

                         Envoy Gateway ──9191──▶ opa (opa-system, EGC-D-10)   external authorization call
                         Envoy Gateway ──8080──▶ keycloak (infra)             fetch of the token signing keys
```

Cilium sees every hop with its real source pod, destination pod and port. The per-service rules already written in `infra/k8s/network-policy/register.yaml` become the enforced controls. The frontend has no connection to register: its image still holds proxy rules for the API paths, which Docker Compose uses, and in the cluster no request reaches them.

The hops below the proxy are plain HTTP when this plan lands. PLAN-TLS adds TLS to each of them.

### 3.2 Edge resources

The current `AuthorizationPolicy` set in `infra/k8s/istio/authorization-policy.yaml` defines three classes of path. Public: the prefix `/w/`, exactly `/workspaces`, exactly `/health`. Denied: `/admin` and everything under it. Everything else needs a validated token. Envoy Gateway attaches a `SecurityPolicy` to an `HTTPRoute`, so each class becomes one route.

Three facts about Envoy Gateway shape the resources below.

- **One `SecurityPolicy` per route.** When two policies target the same route, Envoy Gateway accepts the older one and marks the other `Conflicted`. Each route therefore carries one policy holding every setting for it. Check V-12.
- **Header removal runs before the route is chosen.** Today the three identity headers are removed before any filter runs. A `RequestHeaderModifier` on a route is not known to run that early, so the removal is a `ClientTrafficPolicy` on the Gateway, whose `earlyRequestHeaders` setting acts before routing. Check V-10.
- **The external-authorization filter is moved behind the token filter.** Envoy Gateway's default order runs external authorization before JWT validation. OPA would then receive no `x-user-roles` header and deny. An `EnvoyProxy` resource places it after the authorization filter. Check V-11.
- **A route rule chooses the backend by path and by header (EGC-D-9).** At tag `v1.9.3`, `internal/gatewayapi/route.go` translates a header match of type `RegularExpression` into Envoy's `safe_regex`, which must match the whole header value. A browser sends `Accept: text/html,application/xhtml+xml,…`, so the expression is `(?i).*text/html.*`, the rule the frontend image's nginx applies. `internal/gatewayapi/sort.go` orders rules on the same path by the number of header matches, so the `/w/` rule with the header is tried before the `/w/` rule without it.
- **The default access log writes the path.** `internal/xds/translator/accesslog.go` at `v1.9.3` logs `"x-envoy-origin-path": "%REQ(X-ENVOY-ORIGINAL-PATH?:PATH)%"`. A `/w/{key}` path holds the workspace key, a credential under register's ADR-021. The `EnvoyProxy` sets a format of the same fields without it. Check V-19.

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
    parametersRef:                   # the EnvoyProxy register-proxy, which sets the filter order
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
          - name: register-ingress-tls   # the Secret of the Certificate register-ingress-tls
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
      after: envoy.filters.http.rbac         # authorization rule has passed
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        pod:
          securityContext:                   # the register namespace enforces the restricted
            seccompProfile:                  # Pod Security level, which requires this profile
              type: RuntimeDefault
  telemetry:
    accessLog:
      settings:
        # Envoy Gateway's default fields without x-envoy-origin-path. A capability
        # URL's path is the workspace key, so no field names the path. route_name
        # records which class of path a request took (ADR-INFRA-018 §1).
        - format:
            type: JSON
            json:
              start_time: "%START_TIME%"
              method: "%REQ(:METHOD)%"
              protocol: "%PROTOCOL%"
              response_code: "%RESPONSE_CODE%"
              response_flags: "%RESPONSE_FLAGS%"
              response_code_details: "%RESPONSE_CODE_DETAILS%"
              connection_termination_details: "%CONNECTION_TERMINATION_DETAILS%"
              upstream_transport_failure_reason: "%UPSTREAM_TRANSPORT_FAILURE_REASON%"
              bytes_received: "%BYTES_RECEIVED%"
              bytes_sent: "%BYTES_SENT%"
              duration: "%DURATION%"
              x-envoy-upstream-service-time: "%RESP(X-ENVOY-UPSTREAM-SERVICE-TIME)%"
              x-forwarded-for: "%REQ(X-FORWARDED-FOR)%"
              user-agent: "%REQ(USER-AGENT)%"
              x-request-id: "%REQ(X-REQUEST-ID)%"
              ":authority": "%REQ(:AUTHORITY)%"
              upstream_host: "%UPSTREAM_HOST%"
              upstream_cluster: "%UPSTREAM_CLUSTER%"
              upstream_local_address: "%UPSTREAM_LOCAL_ADDRESS%"
              downstream_local_address: "%DOWNSTREAM_LOCAL_ADDRESS%"
              downstream_remote_address: "%DOWNSTREAM_REMOTE_ADDRESS%"
              requested_server_name: "%REQUESTED_SERVER_NAME%"
              route_name: "%ROUTE_NAME%"
          sinks:
            - type: File
              file: { path: /dev/stdout }
```

The `telemetry.accessLog` fields are those of `api/v1alpha1/envoyproxy_accesslogging_types.go` at `v1.9.3`: `settings[].format` with `type: JSON` and a `json` map, and `sinks[]` of `type: File` with `file.path`. The field list is the default map of `accesslog.go` with its one path entry removed.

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
    # A browser opening a capability URL gets the SPA shell from nginx.
    - matches:
        - path: { type: PathPrefix, value: /w/ }
          headers:
            - { type: RegularExpression, name: Accept, value: "(?i).*text/html.*" }
      backendRefs: [{ name: frontend, port: 8080 }]
    # API calls go to the register server, which trusts the identity headers
    # only because they come from this proxy (ADR-INFRA-007 §1, §2).
    - matches:
        - path: { type: PathPrefix, value: /w/ }
        - path: { type: Exact, value: /workspaces }
        - path: { type: Exact, value: /health }
      backendRefs: [{ name: register, port: 8090 }]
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
                                   # The identity modes need x-user-id on /w/ and /workspaces.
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
      # grpcPort in infra/helm/opa/values.yaml. The ReferenceGrant in opa-system
      # permits this reference (ADR-INFRA-002 §4).
      backendRefs: [{ name: opa, namespace: opa-system, port: 9191 }]
    timeout: 100ms                                  # chosen value: a stalled OPA call fails after 100 ms
    # failOpen: false means OPA unavailability → 403, not allow.
    # Consequence: OPA must have ≥2 replicas + PDB (ADR-INFRA-002).
    failOpen: false
    bodyToExtAuth:
      maxRequestBytes: 8192                         # chosen value: the most of a request body OPA receives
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
    # The policy below refuses every request, so this backend is never reached.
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
    # The API paths that need a token (ADR-INFRA-007 §2).
    - matches:
        - path: { type: PathPrefix, value: /distribution }
        - path: { type: PathPrefix, value: /docs }
      backendRefs: [{ name: register, port: 8090 }]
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
          - { claim: realm_access.roles, header: x-user-roles }   # an array claim
  authorization:
    defaultAction: Deny
    rules:
      - name: any-authenticated
        action: Allow
        principal:
          jwt:
            provider: keycloak
            claims:               # every token the keycloak provider accepts carries this issuer
              - name: iss
                values: ["http://keycloak.infra.svc.cluster.local/realms/register"]
  extAuth:                        # the same OPA call as on the public route
    grpc:
      backendRefs: [{ name: opa, namespace: opa-system, port: 9191 }]
    timeout: 100ms
    # failOpen: false means OPA unavailability → 403, not allow.
    # Consequence: OPA must have ≥2 replicas + PDB (ADR-INFRA-002).
    failOpen: false
    bodyToExtAuth:
      maxRequestBytes: 8192
```

```yaml
# infra/k8s/gateway/referencegrant.yaml  (new)
# Lets the SecurityPolicies in register name the OPA Service in opa-system. Without
# it the external-authorization backend does not resolve, and with failOpen: false
# every request on the two OPA-calling routes is refused (ADR-INFRA-002 §4).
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
```

The grant is required by `internal/gatewayapi/validate.go` at `v1.9.3`, which refuses a backend in another namespace with "Backend ref to %s %s/%s not permitted by any ReferenceGrant.". The controller resolves the Service only because `opa-system` is in its watch list (§3.5). `internal/provider/kubernetes/kubernetes.go` caches Services, EndpointSlices and ConfigMaps for the watched namespaces and its own. The version `v1beta1` is not read from the CRDs Envoy Gateway v1.9.3 installs. Check V-18 reads the version they serve, and the manifest takes that one.

The admin route keeps `frontend:8080` as its backend. Its policy refuses every request, so the backend is never reached.

**The SPA's own files (EGC-D-20, phase 2).** The browser loads the shell at `/`, the bundles and fonts Vite writes under `/assets/` (register's `modules/app/dist/index.html` names `/assets/index-….js` and `/assets/index-….css`) and `/config.json`, which `AppConfigState.scala` fetches at start. It loads them before it holds a token, in every authorization mode. Under the three routes above they fall to `register-authenticated` and get 401. A fourth route serves them:

```yaml
# infra/k8s/gateway/httproute-static.yaml  (new)
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: register-static
  namespace: register
spec:
  parentRefs: [{ name: register-ingress }]
  rules:
    # The SPA's own build files: its shell at /, the bundles and fonts Vite
    # writes under /assets/, and /config.json, which nginx writes at start. The
    # browser loads them before it holds a token, in every authorization mode,
    # and none of them carries workspace data (ADR-INFRA-007 §3).
    - matches:
        - path: { type: Exact, value: / }
          method: GET
        - path: { type: PathPrefix, value: /assets/ }
          method: GET
        - path: { type: Exact, value: /config.json }
          method: GET
      backendRefs: [{ name: frontend, port: 8080 }]
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: register-static
  namespace: register
spec:
  targetRefs:
    - { group: gateway.networking.k8s.io, kind: HTTPRoute, name: register-static }
  # No token check and no OPA call: the route serves public build output only.
  # The rule admits every client address, so the route still carries exactly one
  # policy, and a request this route does not match falls to another route.
  authorization:
    defaultAction: Deny
    rules:
      - name: any-client
        action: Allow
        principal:
          clientCIDRs: ["0.0.0.0/0", "::/0"]
```

Gateway API ranks an `Exact` match and a longer prefix above the `/` prefix of `register-authenticated`, so these three paths reach `register-static`. Any other method on them, and every other path, still reaches the route it reached before. A server-side dry run accepted both objects on 2026-11-18.

The token settings appear in two policies, because a route takes one policy and two routes need them. Both carry the `issuer-sync` annotation of ADR-INFRA-001 §2.

With the three resources above, a request runs in this order: identity headers removed, route chosen, JWT validated and claims injected, authorization, external authorization, upstream. That is the chain ADR-INFRA-009 §1 lists for the waypoint. The Rego in `allow.rego` reads `x-user-roles` and is unchanged, subject to check V-2.

Three behaviours of today's filters are not yet known for Envoy Gateway, and each has a check. The application must not receive the raw token (register ADR-012 §6), check V-14. Today's filter forwards a truncated body to OPA when the body exceeds 8192 bytes, and whether Envoy Gateway truncates or refuses is check V-15. A valid token on a public path must still yield the identity headers, check V-13.

### 3.3 East-west: Cilium

The `helm_release "cilium"` resource in `infra/terraform/modules/platform/main.tf` becomes:

```hcl
resource "helm_release" "cilium" {
  name       = "cilium"
  repository = "https://helm.cilium.io"
  chart      = "cilium"
  version    = var.cilium_version
  namespace  = "kube-system"

  set = [
    # Cilium is the only CNI plugin on the node.
    { name = "cni.exclusive", value = "true" },
    # WireGuard encrypts only traffic between nodes. The cluster has one node,
    # so it encrypts no connection and is not a security control
    # (ADR-INFRA-018 §5).
    { name = "encryption.enabled", value = "true" },
    { name = "encryption.type", value = "wireguard" },
    # Cilium replaces kube-proxy (ADR-INFRA-018 §5).
    { name = "kubeProxyReplacement", value = "true" },
    # Pods use per-packet Service translation. Connect-time translation does not
    # reach pods in a k3d node, and Kata Containers pods need the same setting.
    { name = "socketLB.hostNamespaceOnly", value = "true" },
    # Without kube-proxy, Cilium reaches the API server directly rather than
    # through the kubernetes ClusterIP.
    { name = "k8sServiceHost", value = var.k8s_api_host },
    { name = "k8sServicePort", value = "6443" }, # the k3s API server port
    { name = "bpf.masquerade", value = "true" },
    { name = "operator.replicas", value = "1" }, # single-node — one replica sufficient
  ]
}
```

The block is in the form of Helm provider 3.x, where `set` is a list of objects (§3.13). The `repository`, `chart` and `namespace` arguments are the ones the resource carries today. `var.cilium_version` becomes `1.20.4` (§3.13). The value keys are those of `install/kubernetes/cilium/values.yaml` at `v1.20.4`: `cni.exclusive`, `encryption.type`, `kubeProxyReplacement`, `socketLB.hostNamespaceOnly`, `k8sServiceHost`, `k8sServicePort`, `bpf.masquerade` and `operator.replicas`. The two comment lines above the resource, which explain `cni.exclusive = false` by Istio's CNI plugin, are deleted; the comment inside the block replaces them.

`var.k8s_api_host` is new in `infra/terraform/modules/platform/variables.tf`:

```hcl
variable "k8s_api_host" {
  description = "Address at which Cilium reaches the Kubernetes API server without kube-proxy."
  type        = string
}
```

Both environments pass `k8s_api_host = "127.0.0.1"`. The Cilium agent and operator run in the node's network namespace, and on a single-node k3s or k3d server the API server listens on that node's loopback. This value is chosen here and holds only for a single node; a second node needs the server's address. Check V-6 confirms it.

With kube-proxy replacement on, k3s starts without kube-proxy. In `infra/terraform/envs/local/main.tf` one line joins the `k3d cluster create` arguments after `--k3s-arg "--disable=traefik@server:0" \`:

```
        --k3s-arg "--disable-kube-proxy@server:0" \
```

**The k3d network on destroy (EGC-D-18, phase 2).** `terraform destroy` of the local environment leaves the Docker network `k3d-<cluster_name>`. The registry is attached to that network, so `k3d cluster delete` keeps it, and `k3d registry delete` does not remove it. `EGC-BRINGUP-LOG.md` records the manual `docker network rm`. Terraform destroys a resource before the resources it depends on, so the removal sits in a resource that the registry depends on, and it runs after the registry is deleted. In `infra/terraform/envs/local/main.tf` this resource is added before `null_resource.registry`:

```hcl
# The Docker network k3d creates for the cluster. The registry is attached to
# it, so neither `k3d cluster delete` nor `k3d registry delete` removes it. The
# registry depends on this resource, so its destroy step runs after both. With
# no registry, `k3d cluster delete` has already removed the network, and the
# step does nothing.
resource "null_resource" "k3d_network" {
  triggers = {
    network = "k3d-${var.cluster_name}"
  }

  provisioner "local-exec" {
    when    = destroy
    command = "if docker network inspect ${self.triggers.network} >/dev/null 2>&1; then docker network rm ${self.triggers.network}; fi"
  }
}
```

and `null_resource.registry` gains its dependency as its first line:

```hcl
  depends_on = [null_resource.k3d_network]
```

The destroy step has no `on_failure = continue`. A network that is still in use fails the destroy and names the container, where a silent failure would leave the network for the next apply. Adding `depends_on` does not replace the registry, so the next apply creates only `null_resource.k3d_network` and keeps the registry's images. Check V-24 confirms the network is gone after a destroy.

In `infra/terraform/envs/hetzner/cloud-init.yaml` one key joins `/etc/rancher/k3s/config.yaml` after `disable-network-policy: true`:

```yaml
      # Disable k3s's kube-proxy — Cilium replaces it (ADR-INFRA-018 §5).
      disable-kube-proxy: true
```

k3s servicelb stays, and check V-6 runs it against the new datapath.

NetworkPolicies in `infra/k8s/network-policy/register.yaml`:

- Kept: `default-deny-all`, `allow-egress-dns`.
- Kept and now enforced: `allow-egress-register-to-irmin`, `allow-ingress-irmin-from-register`, `allow-egress-postgres`, `allow-egress-keycloak`, `allow-egress-spicedb`. `allow-egress-postgres` carries the workspace-record connection of EGC-D-8.
- Removed: `allow-hbone-intra-namespace`, `allow-ingress-from-waypoint`, `allow-ingress-opa-from-waypoint`, `allow-egress-waypoint-to-opa`, `allow-egress-waypoint-to-register`, `allow-egress-waypoint-to-istiod`, `allow-egress-ingress-gateway-to-istiod`, `allow-ingress-frontend-from-waypoint`, and `allow-egress-frontend-to-register`, because the frontend no longer calls register (EGC-D-9).
- Removed, subject to check V-4: the four `allow-ingress-*-healthcheck` CiliumNetworkPolicies (OPA, register, Irmin, frontend), whose source `169.254.7.127/32` was ztunnel's rewritten probe address. OPA's moves with OPA: if V-4 fails, its replacement goes to `opa-system`.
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
# The register server trusts the identity headers it receives, so only the pods
# that validated the token may connect (ADR-INFRA-007 §1).
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-ingress-register-from-gateway, namespace: register }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/name: register } }
  ingress:
    - from: [{ podSelector: { matchLabels: { gateway.envoyproxy.io/owning-gateway-name: register-ingress } } }]
      ports: [{ protocol: TCP, port: 8090 }]
```

OPA's rules are in their own file, for the `opa-system` namespace of EGC-D-10:

```yaml
# infra/k8s/network-policy/opa-system.yaml  (new)
# Network policy for the opa-system namespace. OPA answers the edge proxy's
# external-authorization call and makes no call of its own (ADR-INFRA-002 §4).
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
  namespace: opa-system
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
---
# Every default-deny namespace resolves names (ADR-INFRA-004 §5).
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-egress-dns
  namespace: opa-system
spec:
  podSelector: {}
  policyTypes:
    - Egress
  egress:
    - to: []
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
---
# Only the edge proxy pods in register reach OPA, on its gRPC port.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ingress-opa-from-gateway
  namespace: opa-system
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: opa
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: register
          podSelector:
            matchLabels:
              gateway.envoyproxy.io/owning-gateway-name: register-ingress
      ports:
        - protocol: TCP
          port: 9191
```

The `world → 443` CiliumNetworkPolicy of ADR-INFRA-013 §3 is replaced in `register.yaml`. It selects the proxy pods by the owning-gateway label, and it admits the proxy's container port. Envoy Gateway runs the proxy unprivileged, so a listener on a port below 1024 is served from a container port 10000 higher, and the listener on 443 is served from 10443 (vendor documentation, §10). Cilium matches the pod's port after the Service is translated, so the rule names 10443. Check V-17 reads the port from the running pod.

```yaml
# Allow external clients to reach the edge proxy on its HTTPS listener.
#
# The register namespace is default-deny. External LoadBalancer traffic arrives
# at the proxy pod with Cilium identity `world`, so without this rule it is
# dropped. This is the only pod in the namespace with a `world` ingress allow.
# The Gateway's listener is 443; Envoy Gateway serves it from container port
# 10443, which is the port Cilium sees. Token checks, path authorization and
# the OPA call happen in the proxy itself (ADR-INFRA-018).
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: allow-ingress-gateway-from-world
  namespace: register
spec:
  endpointSelector:
    matchLabels:
      gateway.envoyproxy.io/owning-gateway-name: register-ingress
  ingress:
    - fromEntities:
        - world
      toPorts:
        - ports:
            - port: "10443"
              protocol: TCP
```

The `HETZNER NOTE` of today's rule is kept as its last comment paragraph.

`default-deny-all` in `register` denies egress too, so the proxy pods need each destination named. They have five: the frontend, the register server, OPA in `opa-system`, Keycloak for the signing keys, and their own controller, which sends them their configuration.

```yaml
# infra/k8s/network-policy/envoy-gateway.yaml  (new)
# The edge proxy's destinations. register is default-deny in both directions,
# so the proxy pods may connect only to the five destinations named here.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-egress-gateway, namespace: register }
spec:
  podSelector: { matchLabels: { gateway.envoyproxy.io/owning-gateway-name: register-ingress } }
  policyTypes: [Egress]
  egress:
    - to: [{ podSelector: { matchLabels: { app.kubernetes.io/name: frontend } } }]
      ports: [{ protocol: TCP, port: 8080 }]
    - to: [{ podSelector: { matchLabels: { app.kubernetes.io/name: register } } }]
      ports: [{ protocol: TCP, port: 8090 }]
    - to:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: opa-system } }
          podSelector: { matchLabels: { app.kubernetes.io/name: opa } }
      ports: [{ protocol: TCP, port: 9191 }]
    - to:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: infra } }
          podSelector: { matchLabels: { app.kubernetes.io/name: keycloak } }
      ports: [{ protocol: TCP, port: 8080 }]
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: envoy-gateway-system } } }]
      ports: [{ protocol: TCP, port: 18000 }]   # the grpc port of the envoy-gateway Service, which sends the proxy its configuration
```

The `envoy-gateway-system` namespace gets no policy from this plan. No policy selects the controller pod, so it accepts the proxy's connection, as the pods of `cert-manager` and `kube-system` accept theirs today.

If check V-5 fails and EGC-D-1 falls back, every `from` clause above that selects the proxy pods names the namespace `envoy-gateway-system` in its `namespaceSelector`, and `allow-egress-gateway` moves to that namespace.

NetworkPolicies in `infra/k8s/network-policy/infra.yaml`:

- Kept: `default-deny-all`, `allow-egress-dns`.
- Kept and now enforced: `allow-ingress-postgres-from-register`, `allow-ingress-keycloak-from-register`, `allow-ingress-postgres-from-keycloak`, `allow-egress-keycloak-to-postgres`, `allow-ingress-from-argocd`, `allow-ingress-spicedb-from-register`, `allow-egress-spicedb-to-postgres`.
- Removed: `allow-hbone-intra-namespace`, `allow-hbone-from-register`, and `allow-ingress-keycloak-from-istio-system`, which admitted istiod's fetch of the signing keys.
- Removed, subject to check V-4: `allow-ingress-keycloak-healthcheck`, `allow-ingress-spicedb-healthcheck`.
- Added, the ingress side of the Keycloak rule in `allow-egress-gateway`:

```yaml
# Allow the edge proxy to fetch Keycloak's token signing keys. Without this
# rule every token fails validation and every authenticated request gets 401.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ingress-keycloak-from-gateway
  namespace: infra
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: keycloak
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: register
          podSelector:
            matchLabels:
              gateway.envoyproxy.io/owning-gateway-name: register-ingress
      ports:
        # Pod port: NetworkPolicy matches after Service translation, so the
        # Service port (80) never appears here — Keycloak listens on 8080.
        - protocol: TCP
          port: 8080
```

NetworkPolicies in `infra/k8s/network-policy/argocd.yaml`:

- Kept: `default-deny-ingress`.
- Removed: `allow-hbone-intra-namespace`.
- Removed, subject to check V-4: `allow-ingress-kubelet-healthcheck`.
- Added, which admits pods of the `argocd` namespace to each other on every port. Today the tunnel rule admits the same pods to each other, and the tunnel hides the port. This is that rule carried over. Rules per ArgoCD port are not part of this plan.

```yaml
# ArgoCD's own pods call each other: server → redis (6379), server and
# controller → repo-server (8081). Ingress-only, as the rule it replaces: an
# egress policy here would cut argocd-server off from the API server, DNS and
# the git remote.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ingress-intra-namespace
  namespace: argocd
spec:
  podSelector: {}
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector: {}
```

The file's header comment changes with it. Its first line becomes `# Network policy for the argocd namespace.`. Its "WHAT MAKES THIS NAMESPACE DEFAULT-DENY" paragraph names `default-deny-ingress` as the source, and its bootstrap paragraph says the file is applied after `helm install argocd`, and that the `edge-policy` Application reconciles it afterwards.

### 3.4 Encryption when this plan lands

Removing ztunnel removes the encryption it gave to every pod-to-pod connection. EGC-D-3 rules what replaces it: mutual TLS on each connection, which PLAN-TLS installs.

This plan leaves Cilium's WireGuard setting on. WireGuard encrypts only traffic between nodes, and the cluster has one node, so it encrypts no connection. It is not a security control.

Between the two plans the database, SpiceDB and ArgoCD connections are plain. The local k3d cluster is a single node. A constraint I derived from that, which is mine and not a ruling: no environment other than local k3d is brought up between this plan and PLAN-TLS. `docs/THREAT-CATALOG.md` findings H3 and M5 are reworded in phase 6 to say so.

### 3.5 Platform install

In `infra/terraform/modules/platform/main.tf` the section `# ── Istio ambient — service mesh ──` and its four releases `istio_base`, `istio_cni`, `ztunnel` and `istiod` are deleted, and one release takes their place:

```hcl
# ── Envoy Gateway — edge proxy ────────────────────────────────────────────────

# Gateway Namespace Mode (ADR-INFRA-018 §3): the proxy Deployment for a Gateway
# runs in the Gateway's own namespace. The controller watches only the listed
# namespaces and receives a namespace-scoped Role in each, besides its own.
# opa-system is listed because the controller resolves the OPA Service the
# SecurityPolicies name only in a watched namespace (ADR-INFRA-002 §4).
resource "helm_release" "envoy_gateway" {
  depends_on       = [helm_release.cilium]
  name             = "eg"
  repository       = "oci://docker.io/envoyproxy" # the vendor's own OCI registry, ADR-INFRA-012 §2
  chart            = "gateway-helm"
  version          = var.envoy_gateway_version # exact pin, ADR-INFRA-012 §3
  namespace        = "envoy-gateway-system"
  create_namespace = true

  values = [yamlencode({
    config = {
      envoyGateway = {
        provider = {
          type = "Kubernetes"
          kubernetes = {
            deploy = { type = "GatewayNamespace" }
            watch  = { type = "Namespaces", namespaces = ["register", "opa-system"] }
          }
        }
      }
    }
  })]
}
```

The keys are those of the Gateway Namespace Mode task in the vendor's 1.8 documentation (§10).

The chart writes a Role and a RoleBinding into each watched namespace (`templates/namespaced-infra-manager-rbac.yaml` and `templates/envoy-gateway-rbac.yaml` at `v1.9.3`, each a `range` over `watch.namespaces`). The namespaces chart creates `register` and `opa-system`, and ArgoCD syncs it only after the platform is installed, so the second apply on 2026-11-17 failed with `namespaces "register" not found`. The module therefore creates the watched namespaces bare before the release, as Terraform's Helm releases already create `argocd` and `envoy-gateway-system`. The namespaces chart adds the labels and LimitRanges of all four when ArgoCD syncs it. The release above reads `namespaces = local.watched_namespaces` and adds `null_resource.watched_namespaces` to its `depends_on`:

```hcl
locals {
  # The namespaces Envoy Gateway watches (ADR-INFRA-018 §3, ADR-INFRA-002 §4).
  # Each one has an entry in infra/helm/namespaces/values.yaml. ArgoCD applies
  # that file, and only terraform apply changes this list.
  watched_namespaces = ["register", "opa-system"]
}

# Envoy Gateway's chart writes a Role and a RoleBinding into each namespace it
# watches, so those namespaces exist before the chart installs. The namespaces
# chart, which ArgoCD syncs later, adds their Pod Security labels and
# LimitRanges, as it does for argocd and envoy-gateway-system. The step runs
# again on a new cluster, and it creates only a namespace that is missing, so a
# namespace that exists keeps its labels.
resource "null_resource" "watched_namespaces" {
  triggers = {
    cluster_id = var.cluster_id
    namespaces = join(" ", local.watched_namespaces)
  }

  provisioner "local-exec" {
    environment = { KUBECONFIG = var.kubeconfig_path }
    command     = "for ns in ${self.triggers.namespaces}; do kubectl get namespace \"$ns\" >/dev/null 2>&1 || kubectl create namespace \"$ns\" || exit 1; done"
  }
}
```

The module gains `variable "kubeconfig_path"` (string, no default) and `variable "cluster_id"` (string, no default, described as "Identifier of the env root's cluster resource. A new cluster creates the namespaces Envoy Gateway watches again."). It requires `hashicorp/null = "= 3.3.2"` in its `versions.tf`. Both env roots pass `kubeconfig_path = local.kubeconfig_path`. The local root passes `cluster_id = null_resource.cluster.id`, and the Hetzner root passes `cluster_id = hcloud_server.node.id` (EGC-D-16). A list goes through `values` rather than `set`, because a `set` value is a single string.

The release above also pins its controller image by digest and refuses a chart version other than the one the digest was read for (EGC-D-14). Inside `helm_release "envoy_gateway"`, before `values`, and as the first key of its `yamlencode`:

```hcl
  lifecycle {
    precondition {
      condition     = var.envoy_gateway_version == local.image_pins.envoy_gateway.chart
      error_message = "local.image_pins.envoy_gateway holds the image digest for chart ${local.image_pins.envoy_gateway.chart}; update it with the chart version."
    }
  }

    deployment = {
      envoyGateway = {
        image = {
          repository = "docker.io/envoyproxy/gateway"
          tag        = local.image_pins.envoy_gateway.image
        }
      }
    }
```

The chart's `eg.image` helper at `v1.9.3` (`templates/_helpers.tpl`) prints `"%s:%s"` of `deployment.envoyGateway.image.repository` and `.tag`, so the tag `v1.9.3@sha256:…` gives a reference pulled by its digest.

In the same file:

- `helm_release "cert_manager"` changes `depends_on = [helm_release.istiod]` to `depends_on = [helm_release.envoy_gateway]`.
- The header comment's order line becomes `# enforced by the depends_on chain: Cilium → Envoy Gateway → cert-manager →` / `# ArgoCD → Image Updater.`, and its rationale lines, which pointed at `docs/GITOPS-OPERATIONS.md`, become `# Cilium is the CNI in place of flannel, and it replaces kube-proxy as the` / `# service datapath (ADR-INFRA-018 §5).`, because a code comment cites no document other than an ADR.
- The comment above `helm_release "argocd"` loses its `server.insecure` mesh sentence and its "IMPORTANT: helm install creates the argocd namespace WITHOUT the Istio ambient label" block. It keeps the first paragraph and states: `# server.insecure = true: ArgoCD's own TLS listener is disabled. Access from the` / `# operator is via kubectl port-forward, which uses the API server's own TLS.`

In `infra/terraform/modules/platform/variables.tf` the variable `istio_version` is deleted and two are added: `k8s_api_host` (§3.3) and

```hcl
variable "envoy_gateway_version" {
  description = "Envoy Gateway Helm chart version (oci://docker.io/envoyproxy/gateway-helm)."
  type        = string
}
```

In `infra/terraform/envs/local/variables.tf` and `infra/terraform/envs/hetzner/variables.tf` the variable `istio_version` is deleted and this one is added, with the approval record below as its comment:

```hcl
variable "envoy_gateway_version" {
  description = "Envoy Gateway Helm chart version."
  type        = string
  default     = "v1.9.3"
}
```

In `infra/terraform/envs/local/main.tf` and `infra/terraform/envs/hetzner/main.tf` the `module "platform"` call replaces `istio_version = var.istio_version` with:

```hcl
  envoy_gateway_version        = var.envoy_gateway_version
  k8s_api_host                 = "127.0.0.1"
```

`infra/terraform/modules/platform/versions.tf` pins the Helm provider of §3.13. Its header comment names the stack as "(Cilium, Envoy Gateway, cert-manager, ArgoCD, ArgoCD Image Updater)".

The `istioctl` entry leaves `mise.toml`: the comment block that begins `# istioctl — T4 (dev machine).` and the line `"aqua:istio/istio/istioctl" = "1.25.0"`. In `mise.lock` the table `[[tools."aqua:istio/istio/istioctl"]]` and its seven `platforms.*` subtables are deleted. No new command-line tool is needed, because ArgoCD applies every Envoy Gateway resource from `infra/k8s/`.

**Version.** The chart installs CRDs and ClusterRoles, so it is tier T1 under ADR-INFRA-012 §1. The pin is **`v1.9.3`** (EGC-D-12, §3.13). Line 1.9 was first released on 2026-08-15 and v1.9.3 on 2026-10-26. The approval record for both `variables.tf` files:

```
# Vendor: Envoy proxy / CNCF — https://github.com/envoyproxy/gateway
# Security disclosure: SECURITY.md — envoy-gateway-security@googlegroups.com
# Pinned: v1.9.3 (chart oci://docker.io/envoyproxy/gateway-helm)
# Cooldown elapsed: line 1.9 released 2026-08-15 (≥ 30 days, T1 minor); patch 1.9.3 released 2026-10-26 (≥ 14 days, T1 patch)
# Approved: ADR-INFRA-012. Reviewed: 2026-11-17
```

The first apply on 2026-11-17 showed why v1.8.6 cannot run here. Its chart installs Gateway API v1.5.1, whose `tlsroutes.gateway.networking.k8s.io` CRD carries the validation rule `self.all(h, !isIP(h))`, and the API server of k3s v1.30.0 refused it with "undeclared reference to 'isIP'". The vendor's compatibility matrix lists v1.32 to v1.35 for line 1.8, whose end of life was 2026-11-08. Check V-9 stays: whether the Envoy image the chart deploys trusts the compromised eMudhra intermediate certificate authorities.

The namespaces chart drops mesh enrollment:

- `infra/helm/namespaces/templates/namespaces.yaml` loses the `{{- if .meshEnroll }}` block that writes `istio.io/dataplane-mode: ambient`, and the whole second `range` loop, which writes the `<name>-mesh-probe-exclusion-reminder` ConfigMap from `probeExcludePorts`.
- `infra/helm/namespaces/values.yaml` loses `meshEnroll: true` from `argocd`, `register` and `infra`, the commented `probeExcludePorts` line of `infra`, and the comment paragraphs that explain enrollment. The `argocd` comment keeps its Pod Security paragraph. The `infra` comment keeps its last line.
- `infra/helm/namespaces/values.yaml` gains one entry:

```yaml
  # envoy-gateway-system — the Envoy Gateway controller. Helm creates the
  # namespace at install; this entry adds the Pod Security labels, and ArgoCD
  # then keeps them.
  - name: envoy-gateway-system
    podSecurity:
      enforce: restricted
      audit: restricted
      warn: restricted
```

- `infra/helm/namespaces/values.yaml` gains the namespace OPA moves to (EGC-D-10). The `limitRange` values are those of the `register` entry:

```yaml
  # opa-system — OPA, which answers the edge proxy's external-authorization
  # call. Apart from the application so that what deploys the application
  # cannot change the policy (ADR-INFRA-002 §4).
  # Envoy Gateway watches this namespace: local.watched_namespaces in
  # infra/terraform/modules/platform/main.tf names it, and Terraform applies that list.
  - name: opa-system
    podSecurity:
      enforce: restricted
      audit: restricted
      warn: restricted
    limitRange:
      defaultCpu: 500m
      defaultMemory: 512Mi
      defaultRequestCpu: 100m
      defaultRequestMemory: 128Mi
```

- The `register` entry's comment gains the same two lines that name the watch list in `infra/terraform/modules/platform/main.tf`, because the watch list and the namespaces chart are written in two files and applied by two tools.
- `infra/helm/namespaces/values.yaml` gains an entry for the namespace Helm creates for cert-manager, after `envoy-gateway-system`. The cert-manager pods running on 2026-11-17 meet `restricted`: non-root, `RuntimeDefault` seccomp, all capabilities dropped, no privilege escalation.

```yaml
  # cert-manager — the certificate controller. Helm creates the namespace at
  # install; this entry adds the Pod Security labels, and ArgoCD then keeps them.
  - name: cert-manager
    podSecurity:
      enforce: restricted
      audit: restricted
      warn: restricted
```

- `infra/helm/namespaces/Chart.yaml` changes its description to `Declares cluster namespaces with Pod Security admission labels. Managed by ArgoCD — do not apply manually.`
- `infra/helm/namespaces/values-infra-no-mesh.yaml` is deleted. It opted `infra` out of the mesh.
- `infra/helm/namespaces/values.yaml` loses the `kyverno` entry and its comment block, from `# kyverno — admission controller namespace.` to the end of that entry (EGC-D-7).

### 3.6 Where the proxy pods run

By default Envoy Gateway runs the proxy Deployment for every Gateway in its controller's namespace. Gateway Namespace Mode (`config.envoyGateway.provider.kubernetes.deploy.type: GatewayNamespace`) runs it in the Gateway's own namespace. The mode exists on the 1.8 line. With an explicit list of watched namespaces the controller gets a namespace-scoped Role in each one. EGC-D-1 rules this mode, and the list is `[register, opa-system]`: `register` for the Gateway and its proxy, `opa-system` for the OPA Service (EGC-D-10).

The proxy pod meets the `restricted` Pod Security level that `register` enforces. In the source at tag `v1.9.3`, `internal/infrastructure/kubernetes/proxy/resource.go` builds the security context of the `envoy` container and of the `shutdown-manager` container from `resource.DefaultSecurityContext()`. That function in `internal/infrastructure/kubernetes/resource/resource.go` sets `AllowPrivilegeEscalation: false`, drops all capabilities, sets `RunAsNonRoot: true` and `SeccompProfile.Type: RuntimeDefault`. Both containers also run as user and group 65532. A user-supplied container security context is merged over these defaults and never replaces them. The pod-level security context comes from the `EnvoyProxy`'s `provider.kubernetes.envoyDeployment.pod.securityContext` (`resource_provider.go`, `SecurityContext: deploymentConfig.Pod.SecurityContext`). §3.2 sets the seccomp profile there as well, so the requirement is stated in this repository and not only in the controller's defaults. Check V-5 confirms it on the running pod.

### 3.7 ArgoCD objects

`infra/argocd/apps/mesh-policy.yaml` is replaced by `infra/argocd/apps/edge-policy.yaml`. The Application syncs the same directory. Only its name and its comments change:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: edge-policy
  namespace: argocd
  annotations:
    # Wave 3: the edge and network policy layer (Gateway, routes, SecurityPolicy,
    # NetworkPolicy) is in place before app workloads (wave 4) receive traffic.
    # Wave legend: see namespaces.yaml.
    argocd.argoproj.io/sync-wave: "3"
spec:
  project: platform
  source:
    repoURL: git@github.com:risquanter/register-infra.git
    targetRevision: HEAD
    # Deploys all raw Kubernetes manifests under infra/k8s/:
    #   gateway/        — GatewayClass, Gateway, Certificate, HTTPRoutes,
    #                     SecurityPolicies, ClientTrafficPolicy, EnvoyProxy,
    #                     ReferenceGrant (opa-system)
    #   network-policy/ — NetworkPolicy and CiliumNetworkPolicy rules
    #                     (register, opa-system, infra and argocd namespaces)
    #   cert-manager/   — the self-signed ClusterIssuer
    #   rbac/           — Role definitions (viewer, deployer, ci-authz)
    # Uses a directory glob so adding a new manifest file is sufficient —
    # no chart or Application changes needed.
    path: infra/k8s
    directory:
      recurse: true
  destination:
    server: https://kubernetes.default.svc
    # Resources are namespace-scoped; each manifest declares its own namespace.
    namespace: register
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
```

The rename needs no migration. Phase 0b removes the cluster, and the new one never held `mesh-policy`.

Two comments name the old Application. In `infra/argocd/apps/namespaces.yaml` the wave legend becomes `#   0 namespaces → 2 postgresql` / `#   → 3 keycloak/spicedb/register-db/opa/edge-policy → 4 register/irmin/frontend`. Wave 1 held only Kyverno and is left empty, so no other Application's wave changes. In `infra/argocd/apps/opa.yaml` the wave comment becomes `# Wave 3: platform service — synced alongside edge-policy so the OPA` / `# deployment exists when the fail-closed SecurityPolicy is applied.`

`infra/argocd/apps/opa.yaml` also changes its destination (EGC-D-10). The chart writes every object into `.Release.Namespace`, so the destination is the only change:

```yaml
  destination:
    server: https://kubernetes.default.svc
    # OPA runs apart from the application: no project that deploys into
    # register can change it (ADR-INFRA-002 §4).
    namespace: opa-system
```

`infra/argocd/apps/register-db.yaml` (new) deploys the chart of §3.12 that creates register's database:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: register-db
  namespace: argocd
  annotations:
    # Wave 3: the Job needs PostgreSQL (wave 2), and register (wave 4) needs
    # the database. Wave legend: see namespaces.yaml.
    argocd.argoproj.io/sync-wave: "3"
spec:
  # infra project: the Job runs in the infra namespace, where the PostgreSQL
  # superuser's Secret is (ADR-INFRA-006).
  project: infra
  source:
    repoURL: git@github.com:risquanter/register-infra.git
    targetRevision: HEAD
    path: infra/helm/register-db
    helm:
      releaseName: register-db
  destination:
    server: https://kubernetes.default.svc
    namespace: infra
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=false
```

The `infra` AppProject already allows the namespace `infra` and the kind `batch/Job`, so it does not change.

**The AppProject whitelist change** (decision trigger 1, approved on 2026-11-17), in `infra/argocd/projects/platform.yaml`:

- The description becomes `Platform concerns: namespace provisioning, edge policy, network policy, OPA in opa-system. Creates Namespace, ClusterIssuer and GatewayClass (cluster-scoped).`
- `clusterResourceWhitelist` loses `kyverno.io/ClusterPolicy` and its comment (EGC-D-7), and gains:

```yaml
    # Envoy Gateway GatewayClass (infra/k8s/gateway/gatewayclass.yaml)
    - group: gateway.networking.k8s.io
      kind: GatewayClass
```

- `destinations` loses the `istio-system` entry and the `kyverno` entry, each with its comment. The `register` entry's comment becomes `# Edge policy and network policy target register`. The `argocd` entry's comment becomes `# argocd namespace NetworkPolicies`. One entry is added after `register` (EGC-D-10):

```yaml
    # OPA, its NetworkPolicies, the ReferenceGrant for it, and the LimitRange
    # the namespaces chart writes
    - server: https://kubernetes.default.svc
      namespace: opa-system
```
- `namespaceResourceWhitelist` loses `networking.istio.io/EnvoyFilter`, `security.istio.io/RequestAuthentication`, `security.istio.io/AuthorizationPolicy` and `security.istio.io/PeerAuthentication`. It gains:

```yaml
    - group: gateway.envoyproxy.io
      kind: SecurityPolicy
    - group: gateway.envoyproxy.io
      kind: ClientTrafficPolicy
    - group: gateway.envoyproxy.io
      kind: EnvoyProxy
    # Lets the SecurityPolicies in register name OPA in opa-system
    - group: gateway.networking.k8s.io
      kind: ReferenceGrant
```

  Its comment becomes `# Broad enough for edge policy + OPA + network policy + RBAC.`

In `infra/argocd/projects/app.yaml` the description's "Cannot create cluster-scoped resources, Istio policy," becomes "Cannot create cluster-scoped resources, edge policy,".

`infra/argocd/apps/kyverno.yaml` and `infra/argocd/projects/kyverno.yaml` are deleted (EGC-D-7). The root Application syncs the directory `infra/argocd/apps/`, so deleting the file removes the Application, and the `kyverno` AppProject has no Application left.

### 3.8 Static checks

Three conftest policies replace `envoyfilter.rego`, `peerauthentication.rego`, `requestauthentication.rego` and `authorizationpolicy.rego` in phase 2. Each invariant of the four deleted policies that still has a subject is carried over. The header-removal rule of `envoyfilter.rego` moves to `gateway.rego`. The audience and `sub` mapping rules of `requestauthentication.rego` move to `securitypolicy.rego`. So do the identity-header DENY guard and the ALLOW-without-principal rule of `authorizationpolicy.rego`. `peerauthentication.rego` has no subject left. The three files below were run on 2026-11-15 against the manifests of §3.2 and passed, and against a fixture breaking each rule once, where each rule failed with its own message. Six rules were added on 2026-11-17 and have not been run: in `securitypolicy.rego` the OPA reference (EGC-D-10), in `httproute.rego` the allowed backends and the Accept match on the public route (EGC-D-9), in `gateway.rego` the two access-log rules, and in `combined/edge.rego` the ReferenceGrant rule. Phase 2 runs them the same way before the phase closes.

```rego
# tests/conftest/policy/securitypolicy.rego  (new)
# ── Conftest policy: securitypolicy.rego ───────────────────────────────────────
# Verifies the Envoy Gateway SecurityPolicy resources that carry the edge's
# token check, path authorization and OPA call (ADR-INFRA-018).
#
# Run: conftest test infra/k8s/gateway/ -p tests/conftest/policy/
# ──────────────────────────────────────────────────────────────────────────────
package main

import rego.v1

# A SecurityPolicy names exactly one HTTPRoute, so every check a path receives
# is stated on the route that serves it.
deny contains msg if {
	input.kind == "SecurityPolicy"
	refs := object.get(input.spec, "targetRefs", [])
	count(refs) != 1
	msg := sprintf("SecurityPolicy '%s' must name exactly one target, found %d", [input.metadata.name, count(refs)])
}

deny contains msg if {
	input.kind == "SecurityPolicy"
	ref := input.spec.targetRefs[_]
	ref.kind != "HTTPRoute"
	msg := sprintf("SecurityPolicy '%s' targets a %s — it must target an HTTPRoute", [input.metadata.name, ref.kind])
}

# A token provider without audiences accepts a token issued to any client of
# the realm.
deny contains msg if {
	input.kind == "SecurityPolicy"
	provider := input.spec.jwt.providers[_]
	count(object.get(provider, "audiences", [])) == 0
	msg := sprintf("SecurityPolicy '%s' provider '%s' has no audiences — vulnerable to token confusion", [input.metadata.name, provider.name])
}

# The application reads the caller's identity from x-user-id, written from the
# token's sub claim (register ADR-012 §5).
deny contains msg if {
	input.kind == "SecurityPolicy"
	provider := input.spec.jwt.providers[_]
	not maps_sub_to_user_id(provider)
	msg := sprintf("SecurityPolicy '%s' provider '%s' does not map claim 'sub' to header 'x-user-id'", [input.metadata.name, provider.name])
}

maps_sub_to_user_id(provider) if {
	mapping := provider.claimToHeaders[_]
	mapping.claim == "sub"
	mapping.header == "x-user-id"
}

# OPA reads the roles the token filter writes. An OPA call on a route with no
# token check would see only what the client sent.
deny contains msg if {
	input.kind == "SecurityPolicy"
	input.spec.extAuth
	not input.spec.jwt
	msg := sprintf("SecurityPolicy '%s' calls OPA without a jwt block — OPA would see no validated identity", [input.metadata.name])
}

# OPA unreachable must mean 403, never allow (ADR-INFRA-002).
deny contains msg if {
	input.kind == "SecurityPolicy"
	input.spec.extAuth
	object.get(input.spec.extAuth, "failOpen", null) != false
	msg := sprintf("SecurityPolicy '%s' extAuth must set failOpen: false explicitly (ADR-INFRA-002)", [input.metadata.name])
}

# OPA runs in opa-system, apart from the application (ADR-INFRA-002 §4). A
# reference to any other backend sends the authorization call somewhere else.
deny contains msg if {
	input.kind == "SecurityPolicy"
	ref := input.spec.extAuth.grpc.backendRefs[_]
	not is_opa_in_opa_system(ref)
	msg := sprintf("SecurityPolicy '%s' calls %v for external authorization — it must call the Service opa in opa-system on port 9191 (ADR-INFRA-002 §4)", [input.metadata.name, ref])
}

is_opa_in_opa_system(ref) if {
	ref.name == "opa"
	ref.namespace == "opa-system"
	ref.port == 9191
}

deny contains msg if {
	input.kind == "SecurityPolicy"
	input.spec.authorization
	object.get(input.spec.authorization, "defaultAction", "") != "Deny"
	msg := sprintf("SecurityPolicy '%s' authorization must set defaultAction: Deny", [input.metadata.name])
}

# An Allow rule with no token principal admits anonymous callers.
deny contains msg if {
	input.kind == "SecurityPolicy"
	rule := input.spec.authorization.rules[_]
	rule.action == "Allow"
	not rule.principal.jwt
	not is_static_route_policy
	msg := sprintf("SecurityPolicy '%s' rule '%s' allows without a jwt principal", [input.metadata.name, rule.name])
}

# The static route serves the SPA's own build files to callers with no token
# (ADR-INFRA-007 §3). Its policy is the one that admits them, and it carries
# no token check and no OPA call.
is_static_route_policy if {
	input.spec.targetRefs[_].name == "register-static"
	not input.spec.jwt
	not input.spec.extAuth
}

# The token filter writes the identity headers before authorization runs, so a
# Deny rule on one of them matches every authenticated request.
identity_headers := {"x-user-id", "x-user-email", "x-user-roles"}

deny contains msg if {
	input.kind == "SecurityPolicy"
	rule := input.spec.authorization.rules[_]
	rule.action == "Deny"
	walk(rule, [_, value])
	is_string(value)
	lower(value) in identity_headers
	msg := sprintf("SecurityPolicy '%s' rule '%s' denies on identity header '%s', which the token filter sets on every authenticated request", [input.metadata.name, rule.name, value])
}
```

```rego
# tests/conftest/policy/httproute.rego  (new)
# ── Conftest policy: httproute.rego ────────────────────────────────────────────
# Verifies the HTTPRoutes that divide the edge's paths into the SPA's files,
# public, denied and authenticated (ADR-INFRA-007 §3, ADR-INFRA-018).
#
# Run: conftest test infra/k8s/gateway/ -p tests/conftest/policy/
# ──────────────────────────────────────────────────────────────────────────────
package main

import rego.v1

# The public route serves exactly these paths. A wider match would serve a
# protected path with no token required.
public_matches := {
	{"type": "PathPrefix", "value": "/w/"},
	{"type": "Exact", "value": "/workspaces"},
	{"type": "Exact", "value": "/health"},
}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-public"
	match := input.spec.rules[_].matches[_]
	not match.path in public_matches
	msg := sprintf("HTTPRoute register-public matches %v, which is not one of the public paths %v", [match.path, public_matches])
}

# The denied route covers the bare path and the prefix. A PathPrefix of
# "/admin/" does not match the request path "/admin".
deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-admin"
	paths := {m.path | m := input.spec.rules[_].matches[_]}
	required := {{"type": "Exact", "value": "/admin"}, {"type": "PathPrefix", "value": "/admin/"}}
	missing := required - paths
	count(missing) > 0
	msg := sprintf("HTTPRoute register-admin is missing the matches %v", [missing])
}

# Each rule sends to the file server or to the API server (ADR-INFRA-007 §2).
allowed_backends := {{"name": "frontend", "port": 8080}, {"name": "register", "port": 8090}}

deny contains msg if {
	input.kind == "HTTPRoute"
	ref := input.spec.rules[_].backendRefs[_]
	not {"name": ref.name, "port": ref.port} in allowed_backends
	msg := sprintf("HTTPRoute '%s' sends to %s:%v — a rule sends to frontend:8080 or register:8090", [input.metadata.name, ref.name, ref.port])
}

# On the public route the frontend receives browser navigation only. A /w/
# match without the Accept rule would send the SPA's API calls to nginx, whose
# connection to register Cilium drops (ADR-INFRA-007 §2).
html_accept := {"type": "RegularExpression", "name": "Accept", "value": "(?i).*text/html.*"}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-public"
	rule := input.spec.rules[_]
	rule.backendRefs[_].name == "frontend"
	match := rule.matches[_]
	not html_accept in object.get(match, "headers", [])
	msg := sprintf("HTTPRoute register-public sends %v to the frontend without the Accept match %v", [match.path, html_accept])
}

# The static route serves only the SPA's own files, only on GET, only from the
# frontend. A wider match would serve another path with no token required.
static_matches := {
	{"type": "Exact", "value": "/"},
	{"type": "PathPrefix", "value": "/assets/"},
	{"type": "Exact", "value": "/config.json"},
}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-static"
	match := input.spec.rules[_].matches[_]
	not match.path in static_matches
	msg := sprintf("HTTPRoute register-static matches %v, which is not one of the SPA paths %v", [match.path, static_matches])
}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-static"
	match := input.spec.rules[_].matches[_]
	object.get(match, "method", "") != "GET"
	msg := sprintf("HTTPRoute register-static matches %v without method GET", [match.path])
}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-static"
	ref := input.spec.rules[_].backendRefs[_]
	ref.name != "frontend"
	msg := sprintf("HTTPRoute register-static sends to %s — it sends only to the frontend", [ref.name])
}

# Every route attaches to the one front door.
deny contains msg if {
	input.kind == "HTTPRoute"
	not attaches_to_front_door
	msg := sprintf("HTTPRoute '%s' does not attach to the Gateway register-ingress", [input.metadata.name])
}

attaches_to_front_door if {
	input.spec.parentRefs[_].name == "register-ingress"
}

# A route filter that sets an identity header would write a value no token
# vouches for.
identity_headers := {"x-user-id", "x-user-email", "x-user-roles"}

deny contains msg if {
	input.kind == "HTTPRoute"
	filter := input.spec.rules[_].filters[_]
	filter.type == "RequestHeaderModifier"
	op := ["set", "add"][_]
	header := filter.requestHeaderModifier[op][_]
	lower(header.name) in identity_headers
	msg := sprintf("HTTPRoute '%s' %ss identity header '%s' — only the token filter may write it", [input.metadata.name, op, header.name])
}
```

```rego
# tests/conftest/policy/gateway.rego  (new)
# ── Conftest policy: gateway.rego ──────────────────────────────────────────────
# Verifies the front door: the Gateway's listener, the removal of client-sent
# identity headers, and the order in which the proxy runs its checks
# (ADR-INFRA-013 §2, ADR-INFRA-018).
#
# Run: conftest test infra/k8s/gateway/ -p tests/conftest/policy/
# ──────────────────────────────────────────────────────────────────────────────
package main

import rego.v1

# HTTPS only. Tokens and capability URLs are credentials (ADR-INFRA-013 §2).
deny contains msg if {
	input.kind == "Gateway"
	listener := input.spec.listeners[_]
	listener.protocol != "HTTPS"
	msg := sprintf("Gateway '%s' listener '%s' uses %s — only HTTPS is allowed (ADR-INFRA-013 §2)", [input.metadata.name, listener.name, listener.protocol])
}

deny contains msg if {
	input.kind == "Gateway"
	listener := input.spec.listeners[_]
	listener.protocol == "HTTPS"
	not terminates_with_certificate(listener)
	msg := sprintf("Gateway '%s' listener '%s' must terminate TLS with a certificate reference", [input.metadata.name, listener.name])
}

terminates_with_certificate(listener) if {
	listener.tls.mode == "Terminate"
	count(listener.tls.certificateRefs) > 0
}

# The Gateway takes its filter order from an EnvoyProxy resource.
deny contains msg if {
	input.kind == "Gateway"
	object.get(input.spec, ["infrastructure", "parametersRef", "kind"], "") != "EnvoyProxy"
	msg := sprintf("Gateway '%s' does not reference an EnvoyProxy through infrastructure.parametersRef — the default filter order runs OPA before the token filter", [input.metadata.name])
}

# OPA runs after the authorization filter, which runs after the token filter.
# The default order runs it first, and OPA then sees no roles header.
deny contains msg if {
	input.kind == "EnvoyProxy"
	not orders_ext_authz_after_rbac
	msg := sprintf("EnvoyProxy '%s' does not place envoy.filters.http.ext_authz after envoy.filters.http.rbac", [input.metadata.name])
}

orders_ext_authz_after_rbac if {
	entry := input.spec.filterOrder[_]
	entry.name == "envoy.filters.http.ext_authz"
	entry.after == "envoy.filters.http.rbac"
}

# The default access-log format writes the request path, and a capability
# URL's path is the workspace key (ADR-INFRA-018 §1). The EnvoyProxy sets its
# own format, and no value in it names a path.
deny contains msg if {
	input.kind == "EnvoyProxy"
	count(object.get(input.spec, ["telemetry", "accessLog", "settings"], [])) == 0
	msg := sprintf("EnvoyProxy '%s' has no access-log settings — the default format logs x-envoy-origin-path, which holds the workspace key", [input.metadata.name])
}

deny contains msg if {
	input.kind == "EnvoyProxy"
	setting := input.spec.telemetry.accessLog.settings[_]
	walk(object.get(setting, "format", {}), [_, value])
	is_string(value)
	contains(upper(value), "PATH")
	msg := sprintf("EnvoyProxy '%s' access-log format names a path (%s) — a capability URL's path is the workspace key", [input.metadata.name, value])
}

# A client-sent identity header is removed before routing. A removal that
# leaves one of the three lets the client forge it (register ADR-012 §6).
identity_headers := {"x-user-id", "x-user-email", "x-user-roles"}

deny contains msg if {
	input.kind == "ClientTrafficPolicy"
	removed := {lower(h) | h := input.spec.headers.earlyRequestHeaders.remove[_]}
	missing := identity_headers - removed
	count(missing) > 0
	msg := sprintf("ClientTrafficPolicy '%s' does not remove the identity headers %v", [input.metadata.name, missing])
}
```

Two checks need every edge manifest at once, so they live in a fourth policy that conftest runs with `--combine`. In that mode conftest passes one array of `{path, contents}` entries, one entry per YAML document (observed with conftest 0.69.0 on 2026-11-15). The first check is the static form of check V-12.

```rego
# tests/conftest/policy/combined/edge.rego  (new)
# ── Conftest policy: combined/edge.rego ────────────────────────────────────────
# Checks that need every edge manifest at once. conftest passes them as one
# array of {path, contents} when run with --combine.
#
# Run: conftest test --combine --namespace combined \
#        -p tests/conftest/policy/combined infra/k8s/gateway/
# ──────────────────────────────────────────────────────────────────────────────
package combined

import rego.v1

docs := [d.contents | d := input[_]]

# Envoy Gateway applies the oldest of two SecurityPolicies that name one route
# and marks the other Conflicted, so a second policy's checks do not run.
deny contains msg if {
	route := docs[_]
	route.kind == "HTTPRoute"
	n := count([p |
		p := docs[_]
		p.kind == "SecurityPolicy"
		p.spec.targetRefs[_].name == route.metadata.name
	])
	n != 1
	msg := sprintf("HTTPRoute '%s' is named by %d SecurityPolicies — it must be named by exactly one", [route.metadata.name, n])
}

# Every Gateway has a ClientTrafficPolicy that removes the identity headers.
deny contains msg if {
	gw := docs[_]
	gw.kind == "Gateway"
	not header_removal_targets(gw.metadata.name)
	msg := sprintf("Gateway '%s' has no ClientTrafficPolicy removing x-user-id, x-user-email and x-user-roles", [gw.metadata.name])
}

header_removal_targets(name) if {
	ctp := docs[_]
	ctp.kind == "ClientTrafficPolicy"
	ctp.spec.targetRefs[_].name == name
	removed := {lower(h) | h := ctp.spec.headers.earlyRequestHeaders.remove[_]}
	{"x-user-id", "x-user-email", "x-user-roles"} - removed == set()
}

# A SecurityPolicy that names a Service in another namespace needs a
# ReferenceGrant there. Without one the backend does not resolve, and with
# failOpen: false every request on the route is refused (ADR-INFRA-002 §4).
deny contains msg if {
	p := docs[_]
	p.kind == "SecurityPolicy"
	ref := p.spec.extAuth.grpc.backendRefs[_]
	target_ns := object.get(ref, "namespace", p.metadata.namespace)
	target_ns != p.metadata.namespace
	not reference_granted(p.metadata.namespace, target_ns, ref.name)
	msg := sprintf("SecurityPolicy '%s' names Service %s/%s and no ReferenceGrant in %s permits it", [p.metadata.name, target_ns, ref.name, target_ns])
}

reference_granted(from_ns, to_ns, name) if {
	grant := docs[_]
	grant.kind == "ReferenceGrant"
	grant.metadata.namespace == to_ns
	from := grant.spec.from[_]
	from.group == "gateway.envoyproxy.io"
	from.kind == "SecurityPolicy"
	from.namespace == from_ns
	to := grant.spec.to[_]
	to.group == ""
	to.kind == "Service"
	object.get(to, "name", name) == name
}
```

The per-file run loads `package main` only, so `combined/edge.rego` does not run there.

**`tests/conftest/policy/ciliumnetworkpolicy.rego`** is rewritten in phase 3. Its three rules on the probe address go, with the policies they check. Its world rule stays, and the front door is recognised by the owning-gateway label and the container port of §3.3:

```rego
# ── Conftest policy: ciliumnetworkpolicy.rego ──────────────────────────────────
# Verifies that only the edge proxy admits Cilium identity `world`, and only on
# its HTTPS container port (ADR-INFRA-013 §3).
#
# Run: conftest test infra/k8s/network-policy/ -p tests/conftest/policy/
# ──────────────────────────────────────────────────────────────────────────────
package main

import rego.v1

# No CiliumNetworkPolicy may use fromEntities: world, with one exception: the
# edge proxy's front door. The exception must carry the canonical name, select
# only the proxy pods, and admit the HTTPS container port and nothing else.
deny contains msg if {
	input.kind == "CiliumNetworkPolicy"
	entity := input.spec.ingress[_].fromEntities[_]
	entity == "world"
	not is_gateway_front_door
	msg := sprintf("CiliumNetworkPolicy '%s' uses fromEntities: world — only the edge proxy's front door may (ADR-INFRA-013 §3: owning-gateway selector + port 10443 only)", [input.metadata.name])
}

is_gateway_front_door if {
	input.metadata.name == "allow-ingress-gateway-from-world"
	input.spec.endpointSelector.matchLabels["gateway.envoyproxy.io/owning-gateway-name"] == "register-ingress"
	ports := {p.port | p := input.spec.ingress[_].toPorts[_].ports[_]}
	ports == {"10443"} # Envoy Gateway serves listener 443 from container port 10443
}
```

If check V-4 fails, a health-check rule with `fromEntities: [host]` returns to each namespace, and the rule on its shape returns with it, naming `host` where today's names `169.254.7.127/32`.

**`tests/run-regression.sh`**, phase 1 of the script. The four `infra/k8s/istio/*.yaml` entries and the two `network-policy/register.yaml` and `network-policy/infra.yaml` entries of `CONFTEST_TARGETS` are replaced by two directory entries, so `argocd.yaml` and `envoy-gateway.yaml` are checked too:

```bash
      "${ROOT_DIR}/infra/k8s/gateway"
      "${ROOT_DIR}/infra/k8s/network-policy"
```

and after the `for target` loop, inside the same `if command -v conftest` branch:

```bash
    echo "  conftest (combined): gateway/"
    if ! conftest test --combine --namespace combined \
        -p "${CONFTEST_POLICY}/combined" "${ROOT_DIR}/infra/k8s/gateway" 2>&1; then
      FAILURES=$((FAILURES + 1))
    fi
```

The `if [ -f "$target" ]` test in the loop becomes `if [ -e "$target" ]`, because two targets are now directories.

**The watch-list check (EGC-D-17, phase 2).** The platform module creates each namespace in Envoy Gateway's watch list without labels (§3.5), and its entry in `infra/helm/namespaces/values.yaml` gives it its Pod Security labels and LimitRange. A namespace added to the watch list alone would run with no Pod Security level, and nothing would fail. `pod-security.bats` test 5.3 sees it only for the namespaces it names, and only on a live cluster. A fifth policy compares the two files statically. conftest 0.69.0 parses the module's `locals` blocks as a list and the chart's `namespaces` as a list of entries, and `--combine` passes both in one input (observed on 2026-11-18). The policy uses its own package, so the run against `infra/k8s/gateway/` with `--namespace combined` does not evaluate it.

```rego
# tests/conftest/policy/combined/watchlist.rego  (new)
# ── Conftest policy: combined/watchlist.rego ───────────────────────────────────
# Checks that every namespace in Envoy Gateway's watch list has an entry in the
# namespaces chart. The platform module creates each watched namespace without
# labels, and the chart's entry is what gives it its Pod Security labels and
# LimitRange.
#
# Run: conftest test --combine --namespace watchlist \
#        -p tests/conftest/policy/combined \
#        infra/terraform/modules/platform/main.tf infra/helm/namespaces/values.yaml
# ──────────────────────────────────────────────────────────────────────────────
package watchlist

import rego.v1

docs := [d.contents | d := input[_]]

watched := {ns |
	block := docs[_].locals[_]
	ns := block.watched_namespaces[_]
}

charted := {entry.name | entry := docs[_].namespaces[_]}

deny contains msg if {
	not watch_list_defined
	msg := "no locals block defines watched_namespaces — the check has no watch list to compare"
}

watch_list_defined if {
	block := docs[_].locals[_]
	block.watched_namespaces
}

deny contains msg if {
	count(charted) == 0
	msg := "no namespaces entries found — the check has no chart entries to compare"
}

deny contains msg if {
	ns := watched[_]
	not charted[ns]
	msg := sprintf("namespace '%s' is in Envoy Gateway's watch list and has no entry in infra/helm/namespaces/values.yaml, so nothing gives it Pod Security labels", [ns])
}
```

The two guard rules make the check fail when either input is missing, instead of passing with nothing to compare. In `tests/run-regression.sh`, after the combined run on `gateway/`:

```bash
    echo "  conftest (combined): watch list"
    if ! conftest test --combine --namespace watchlist \
        -p "${CONFTEST_POLICY}/combined" \
        "${ROOT_DIR}/infra/terraform/modules/platform/main.tf" \
        "${ROOT_DIR}/infra/helm/namespaces/values.yaml" 2>&1; then
      FAILURES=$((FAILURES + 1))
    fi
```

Check V-25 runs it against today's files and against a copy of the module with a namespace added to the watch list.

### 3.9 Live checks

Every suite that sends requests to the edge uses one ingress address. `INGRESS` defaults to `https://localhost:8443`, which is the k3d load-balancer mapping of port 443 in `infra/terraform/envs/local/main.tf`. Each suite's `http_status` helper gains `-k`, because the certificate is issued by `selfsigned-local`. Today's default, `http://localhost:8080`, reaches port 80, where no listener exists.

Each suite's `require_waypoint` helper is replaced by:

```bash
# Require the Envoy Gateway proxy pod to be running. Sets PROXY_POD.
require_proxy() {
    PROXY_POD=$(kubectl -n register get pods \
        -l gateway.envoyproxy.io/owning-gateway-name=register-ingress \
        --field-selector=status.phase=Running \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
    [ -n "$PROXY_POD" ] || skip "edge proxy pod not found"
}
```

and each call to `require_waypoint` becomes `require_proxy`.

Two helpers are shared by the suites that read policy state, and go in a new section at the end of `tests/bats/helpers/register-probe.bash`:

```bash
# policy_accepted <kind> <name>
# True when every ancestor of the policy reports Accepted=True. Envoy Gateway
# reports a second policy on the same route as Accepted=False, reason
# Conflicted.
policy_accepted() {
    kubectl -n register get "$1" "$2" -o json 2>/dev/null | jq -e '
        [.status.ancestors[]?.conditions[]? | select(.type == "Accepted")]
        | length > 0 and all(.status == "True")' >/dev/null
}

# security_policy <name>
# The SecurityPolicy as JSON, or nothing when it is absent.
security_policy() {
    kubectl -n register get securitypolicy "$1" -o json 2>/dev/null || true
}

# opa_headers_for <marker>
# The request headers OPA received for the last request whose path carries the
# marker, read from OPA's console decision log (decisionLogsConsole: true in
# infra/helm/opa/values.yaml). OPA runs after the token filter, so these are
# the headers the proxy forwards upstream. --tail=-1 because a selector limits
# kubectl logs to ten lines per pod otherwise.
opa_headers_for() {
    kubectl -n opa-system logs -l app.kubernetes.io/name=opa --since=2m --tail=-1 2>/dev/null \
        | grep -F "$1" | tail -n1 \
        | jq -c '.input.attributes.request.http.headers // empty' 2>/dev/null
}

# probe_marker
# A query string unique to one test run. Gateway API path matches ignore the
# query, so it changes no route.
probe_marker() { echo "probe=$(date +%s%N)"; }
```

The decision log's field names (`input.attributes.request.http.headers`) are those of OPA's Envoy plugin input. Check V-13 confirms them on the first run.

#### `tests/bats/header-security.bats`

Kept unchanged: 2.1, 2.2, 2.3, 2.4, 3.1, 3.2, 3.3, 4.1. The suite gains `load "helpers/register-probe"` for the shared helpers. The header comment's first paragraph names the defence layers as: removal at the Gateway, token validation, header injection from the validated token, and Cilium admitting the application only from the edge proxy.

Group 1 inspected the waypoint's configuration dump. It is replaced by the state Envoy Gateway reports for each resource, because the proxy image has no shell from which to read its admin port:

```bash
# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 1: Edge resources accepted by Envoy Gateway
# ══════════════════════════════════════════════════════════════════════════════

@test "1.1 the Gateway is programmed" {
    local programmed
    programmed=$(kubectl -n register get gateway register-ingress \
        -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || echo "")
    [ "$programmed" = "True" ]
}

@test "1.2 the ClientTrafficPolicy removing identity headers is accepted" {
    policy_accepted clienttrafficpolicy register-strip-identity-headers
}

@test "1.3 every SecurityPolicy is accepted, none conflicted (check V-12)" {
    local p
    for p in register-static register-public register-authenticated register-admin-deny; do
        policy_accepted securitypolicy "$p" || { echo "not accepted: $p" >&2; false; }
    done
}

@test "1.4 the Gateway takes its filter order from EnvoyProxy register-proxy" {
    local kind name
    kind=$(kubectl -n register get gateway register-ingress \
        -o jsonpath='{.spec.infrastructure.parametersRef.kind}' 2>/dev/null || echo "")
    name=$(kubectl -n register get gateway register-ingress \
        -o jsonpath='{.spec.infrastructure.parametersRef.name}' 2>/dev/null || echo "")
    [ "$kind" = "EnvoyProxy" ]
    [ "$name" = "register-proxy" ]
}
```

Test 3.4 read the headers the application received from a `/debug/headers` endpoint. The register application has no such endpoint, so the test always skipped. It is rewritten to read OPA's decision log, and group 3 gains checks V-13 and V-14 in the same form:

```bash
@test "3.4 the forwarded x-user-id is the token's sub, not the forged value" {
    require_ingress
    ensure_token || skip "no JWT available"
    local marker headers jwt_sub
    marker=$(probe_marker)
    http_status -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" \
        -H "x-user-id: forged-should-be-stripped" "${INGRESS}/risk-trees?${marker}" >/dev/null
    headers=$(opa_headers_for "$marker")
    [ -n "$headers" ] || skip "no OPA decision log entry for the request"
    jwt_sub=$(echo "$KEYCLOAK_TOKEN" | cut -d. -f2 | base64 -d 2>/dev/null | jq -r '.sub // empty')
    [ "$(echo "$headers" | jq -r '."x-user-id" // empty')" = "$jwt_sub" ]
}

@test "3.5 the raw token is not forwarded upstream (check V-14)" {
    require_ingress
    ensure_token || skip "no JWT available"
    local marker headers
    marker=$(probe_marker)
    http_status -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}/risk-trees?${marker}" >/dev/null
    headers=$(opa_headers_for "$marker")
    [ -n "$headers" ] || skip "no OPA decision log entry for the request"
    # register ADR-012 §6: the application receives the identity headers, never
    # the bearer token they were taken from.
    [ "$(echo "$headers" | jq -r '.authorization // empty')" = "" ]
}

@test "3.6 a valid token on a public path still yields x-user-id (check V-13)" {
    require_ingress
    ensure_token || skip "no JWT available"
    local marker headers jwt_sub
    marker=$(probe_marker)
    http_status -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}/workspaces?${marker}" >/dev/null
    headers=$(opa_headers_for "$marker")
    [ -n "$headers" ] || skip "no OPA decision log entry for the request"
    jwt_sub=$(echo "$KEYCLOAK_TOKEN" | cut -d. -f2 | base64 -d 2>/dev/null | jq -r '.sub // empty')
    [ "$(echo "$headers" | jq -r '."x-user-id" // empty')" = "$jwt_sub" ]
}

@test "3.7 a tampered token on a public path is rejected, not ignored" {
    require_ingress
    run http_status \
        -H "Authorization: Bearer eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJmYWtlIiwiZXhwIjoxfQ.invalid" \
        "${INGRESS}/workspaces"
    # jwt.optional admits a missing token, never an invalid one.
    [ "$output" = "401" ]
}
```

Test 4.2 asserted PeerAuthentication STRICT. It is retired, and its subject moves to `encryption.bats`.

Group 5 checked the Istio resources. It is replaced:

```bash
# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 5: Edge resource integrity
# ══════════════════════════════════════════════════════════════════════════════

@test "5.1 the authenticated route's token provider names the issuer" {
    local issuer
    issuer=$(security_policy register-authenticated | jq -r '.spec.jwt.providers[0].issuer // empty')
    [ "$issuer" = "http://keycloak.infra.svc.cluster.local/realms/register" ]
}

@test "5.2 both token providers map sub to x-user-id" {
    local p
    for p in register-public register-authenticated; do
        security_policy "$p" | jq -e '
            .spec.jwt.providers[0].claimToHeaders[]
            | select(.claim == "sub" and .header == "x-user-id")' >/dev/null \
            || { echo "no sub mapping: $p" >&2; false; }
    done
}

@test "5.3 the ClientTrafficPolicy removes all three identity headers" {
    local removed
    removed=$(kubectl -n register get clienttrafficpolicy register-strip-identity-headers \
        -o jsonpath='{.spec.headers.earlyRequestHeaders.remove[*]}' 2>/dev/null || echo "")
    [[ " $removed " == *" x-user-id "* ]]
    [[ " $removed " == *" x-user-email "* ]]
    [[ " $removed " == *" x-user-roles "* ]]
}

@test "5.4 no Deny authorization rule names an identity header (C1 guard)" {
    local hits
    hits=$(kubectl -n register get securitypolicy -o json 2>/dev/null | jq -r '
        [.items[].spec.authorization.rules[]? | select(.action == "Deny")
         | tostring | ascii_downcase
         | select(test("x-user-(id|email|roles)"))] | length')
    [ "${hits:-0}" = "0" ]
}

@test "5.5 both OPA-calling policies fail closed" {
    local p
    for p in register-public register-authenticated; do
        [ "$(security_policy "$p" | jq -r '.spec.extAuth.failOpen')" = "false" ] \
            || { echo "not fail-closed: $p" >&2; false; }
    done
}
```

#### `tests/bats/opa-authz.bats`

Kept unchanged apart from `require_proxy`, `INGRESS` and `-k`: 1.1, 1.2, 2.1, 3.1, 3.2, 4.1, 4.2, 5.1 to 5.4, 6.1, 6.2, 7.1 to 7.4, 8.1, 8.2. In 1.1, 1.2 and 7.1 to 7.4 every `kubectl -n register` that reads OPA's pods or its ConfigMap `opa-policy` becomes `kubectl -n opa-system` (EGC-D-10), and 1.1's name becomes "OPA pod is running in opa-system namespace". The header comment's first line becomes "Tests the live OPA policy through Envoy Gateway's external authorization call."

Tests 1.3 and 1.4 read the EnvoyFilter. They become:

```bash
@test "1.3 the OPA call is fail-closed (failOpen: false)" {
    local fo
    fo=$(security_policy register-authenticated | jq -r '.spec.extAuth.failOpen')
    [ "$fo" = "false" ]
}

@test "1.4 the OPA call times out within 200ms (latency guard)" {
    local timeout ms
    timeout=$(security_policy register-authenticated | jq -r '.spec.extAuth.timeout // empty')
    [ -n "$timeout" ] || skip "could not extract timeout"
    # A Gateway API duration such as "100ms" or "1s".
    case "$timeout" in
        *ms) ms="${timeout%ms}" ;;
        *s)  ms=$(( ${timeout%s} * 1000 )) ;;
        *)   echo "unrecognised duration: $timeout" >&2; false ;;
    esac
    [ "$ms" -le 200 ]
}
```

Group 3 gains check V-11, the filter order seen from OPA:

```bash
@test "3.3 OPA receives the roles header the token filter wrote (check V-11)" {
    require_ingress
    require_proxy
    ensure_token || skip "no JWT available"
    local marker headers
    marker=$(probe_marker)
    run http_status -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}/risk-trees?${marker}"
    # A 403 here with a valid recognised-role token means OPA ran before the
    # token filter and saw no x-user-roles.
    [[ "$output" =~ ^(200|404)$ ]]
    headers=$(opa_headers_for "$marker")
    [ -n "$headers" ] || skip "no OPA decision log entry for the request"
    [ -n "$(echo "$headers" | jq -r '."x-user-roles" // empty')" ]
}
```

The suite gains `load "helpers/register-probe"` for `security_policy`, `opa_headers_for` and `probe_marker`.

#### `tests/bats/admin-path-deny.bats`

Today the suite sends `/admin` requests from a pod in the cluster to the register Service, so that the waypoint is on the path and nginx is not. Once this plan lands, a request from a pod in the cluster passes no proxy, and Cilium admits the register pod only from the edge proxy pods. The edge is reached only over the ingress. A refusal there is still attributable: nginx answers `/admin` with the SPA shell and status 200, so a 403 can only come from the proxy.

The header comment is rewritten to say so. Its section "WHY GROUP 2 USES A VALID TOKEN" stays, with "require-jwt" replaced by "a valid token" and "deny-admin-paths" by "register-admin-deny". `load "helpers/register-probe"` stays, for the two policy helpers. `setup` sets `POLICY="register-admin-deny"` and `ROUTE="register-admin"`. `teardown`, `require_waypoint`, `require_register_app` and `waypoint_config_dump` are deleted. `require_policy` becomes:

```bash
require_policy() {
    kubectl -n register get securitypolicy "$POLICY" -o name >/dev/null 2>&1 \
        || skip "SecurityPolicy ${POLICY} not applied to the cluster"
}
```

Groups 1 and 2 are replaced. Group 3 is kept, with 3.1's comment reworded to "Without the deny route, nginx answered the catch-all with index.html and status 200. A 403 is the proxy refusing one hop earlier."

```bash
# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 1: the deny route and its policy exist and were accepted
# ══════════════════════════════════════════════════════════════════════════════

@test "1.1 register-admin-deny denies by default and allows nothing" {
    require_policy
    local action rules
    action=$(security_policy "$POLICY" | jq -r '.spec.authorization.defaultAction')
    rules=$(security_policy "$POLICY" | jq -r '.spec.authorization.rules // [] | length')
    [ "$action" = "Deny" ]
    [ "$rules" = "0" ]
}

@test "1.2 register-admin-deny names the register-admin route and nothing else" {
    require_policy
    local targets
    targets=$(security_policy "$POLICY" | jq -r '[.spec.targetRefs[] | "\(.kind)/\(.name)"] | join(",")')
    [ "$targets" = "HTTPRoute/${ROUTE}" ]
}

@test "1.3 register-admin covers the bare /admin path and the /admin/ prefix" {
    local matches
    matches=$(kubectl -n register get httproute "$ROUTE" -o json 2>/dev/null | jq -r '
        [.spec.rules[].matches[].path | "\(.type):\(.value)"] | sort | join(",")')
    # A PathPrefix of "/admin/" never matches the request path "/admin".
    [ "$matches" = "Exact:/admin,PathPrefix:/admin/" ]
}

@test "1.4 Envoy Gateway accepted register-admin-deny" {
    require_policy
    policy_accepted securitypolicy "$POLICY"
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 2: the proxy refuses /admin
# ══════════════════════════════════════════════════════════════════════════════

@test "2.1 a valid token is accepted on another protected path (control)" {
    require_ingress
    ensure_token || skip "no JWT available"
    run http_status -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}/risk-trees"
    # Without this control a 403 below could mean a token the proxy rejects.
    [ "$output" != "401" ]
    [ "$output" != "403" ]
}

@test "2.2 an authenticated request to /admin is refused" {
    require_ingress
    require_policy
    ensure_token || skip "no JWT available"
    run http_status -X DELETE -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}${ADMIN_PATH}"
    [ "$output" = "403" ]
}

@test "2.3 the refusal comes from Envoy's authorization filter" {
    require_ingress
    require_policy
    ensure_token || skip "no JWT available"
    local body
    body=$(curl -sk --connect-timeout 5 --max-time 10 -X DELETE \
        -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}${ADMIN_PATH}" 2>/dev/null || echo "")
    # Envoy's RBAC filter, which Envoy Gateway's authorization block configures,
    # answers with this fixed body. OPA and the application answer with JSON.
    echo "$body" | grep -q "RBAC: access denied"
}

@test "2.4 an unauthenticated request to /admin is refused as well" {
    require_ingress
    require_policy
    run http_status -X DELETE "${INGRESS}/admin"
    [ "$output" = "403" ]
}
```

`ensure_token` and the Keycloak settings of `setup` are copied from `header-security.bats`.

#### `tests/bats/helpers/register-probe.bash`

The helper keeps its pod and its API, and gains two things. The target may be a full URL: `register_probe_apply` uses `${path}` as the URL when it begins with `http`, and `${REGISTER_URL}${path}` otherwise. The log gains a second line, `exit=<curl exit code>`, so a test can tell a connection Cilium dropped (exit 28, timeout) from one nothing listened on (exit 7, refused). In the pod's script, `curl … "${REGISTER_URL}${path}"` becomes:

```sh
          case "${path}" in http*) URL="${path}" ;; *) URL="${REGISTER_URL}${path}" ;; esac
          curl -sS -o /tmp/body -w '%{http_code}\n' --max-time 15 \\
            -X ${method} ${auth_arg} "\${URL}"
          echo "exit=\$?"
          cat /tmp/body 2>/dev/null || true
```

The `|| true` keeps the pod `Succeeded` when curl wrote no body, as on a timeout. Without it `register_probe` reports failure, and a test expecting a dropped connection skips instead of passing.

and the accessors become:

```bash
register_probe_status() { head -n1 "$1"; }
register_probe_exit()   { sed -n '2s/^exit=//p' "$1"; }
register_probe_body()   { tail -n +3 "$1"; }
```

The header comment is rewritten. The probe runs as a pod labelled like the register application, so Cilium applies the register pod's own rules to it. It is used to show which connections those rules permit. It no longer describes a path through a waypoint. The log contract paragraph names the three lines.

#### `tests/bats/network-isolation.bats`

Kept unchanged: 1.1 to 1.4, 3.5 to 3.8, 3.10 to 3.12, 5.1 and 5.2. The header's layer list becomes: default-deny-all (register, opa-system and infra), the edge path (proxy → frontend, proxy → register, proxy → OPA in opa-system, proxy → Keycloak), per-service rules on application ports, and the cross-namespace rules. Test 5.1's comment says "(blocked by NetworkPolicy)".

Retired, with what they checked: group 2 (the tunnel rules), 3.1 to 3.4 (the waypoint rules), 3.9 (istiod's key fetch), group 4 (the probe-address rules, subject to check V-4), 5.3 and 5.4 (waypoint ports and labels). They are replaced by:

```bash
# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 2: The edge path — structural verification
# ══════════════════════════════════════════════════════════════════════════════

@test "2.1 the proxy may reach the frontend, register, OPA, Keycloak and its controller" {
    local dests
    dests=$(kubectl -n register get networkpolicy allow-egress-gateway -o json 2>/dev/null | jq -r '
        [.spec.egress[] | "\(.ports[0].port)"] | sort | join(",")')
    [ "$dests" = "18000,8080,8080,8090,9191" ]
}

@test "2.2 the frontend admits the proxy on 8080 only" {
    netpol_exists register allow-ingress-frontend-from-gateway
    [ "$(kubectl -n register get networkpolicy allow-ingress-frontend-from-gateway \
        -o jsonpath='{.spec.ingress[0].ports[0].port}')" = "8080" ]
}

@test "2.3 OPA in opa-system admits the proxy in register on 9191 only" {
    local from_ns from_label port
    from_ns=$(kubectl -n opa-system get networkpolicy allow-ingress-opa-from-gateway \
        -o jsonpath='{.spec.ingress[0].from[0].namespaceSelector.matchLabels.kubernetes\.io/metadata\.name}' 2>/dev/null || echo "")
    from_label=$(kubectl -n opa-system get networkpolicy allow-ingress-opa-from-gateway \
        -o jsonpath='{.spec.ingress[0].from[0].podSelector.matchLabels.gateway\.envoyproxy\.io/owning-gateway-name}' 2>/dev/null || echo "")
    port=$(kubectl -n opa-system get networkpolicy allow-ingress-opa-from-gateway \
        -o jsonpath='{.spec.ingress[0].ports[0].port}' 2>/dev/null || echo "")
    [ "$from_ns" = "register" ]
    [ "$from_label" = "register-ingress" ]
    [ "$port" = "9191" ]
}

@test "2.4 the register application admits the edge proxy on 8090 only" {
    local from_label port
    from_label=$(kubectl -n register get networkpolicy allow-ingress-register-from-gateway \
        -o jsonpath='{.spec.ingress[0].from[0].podSelector.matchLabels.gateway\.envoyproxy\.io/owning-gateway-name}' 2>/dev/null || echo "")
    port=$(kubectl -n register get networkpolicy allow-ingress-register-from-gateway \
        -o jsonpath='{.spec.ingress[0].ports[0].port}' 2>/dev/null || echo "")
    [ "$from_label" = "register-ingress" ]
    [ "$port" = "8090" ]
}

@test "2.5 Keycloak admits the proxy for its signing keys" {
    netpol_exists infra allow-ingress-keycloak-from-gateway
}

@test "2.6 no rule admits the tunnel port 15008" {
    local hits
    hits=$(kubectl get networkpolicy -A -o json 2>/dev/null | jq -r '
        [.items[] | .spec.ingress[]?, .spec.egress[]? | .ports[]? | select(.port == 15008)] | length')
    [ "${hits:-0}" = "0" ]
}

@test "2.7 no rule lets the frontend reach the register application" {
    local hits
    # The register server trusts the identity headers it receives; only the
    # edge proxy may hand them to it.
    hits=$(kubectl -n register get networkpolicy -o json 2>/dev/null | jq -r '
        [.items[] | select(.spec.podSelector.matchLabels["app.kubernetes.io/name"] == "frontend")
         | .spec.egress[]? | .to[]? | select(.podSelector.matchLabels["app.kubernetes.io/name"] == "register")]
        | length')
    [ "${hits:-0}" = "0" ]
}

@test "2.8 opa-system denies by default in both directions" {
    local types
    types=$(kubectl -n opa-system get networkpolicy default-deny-all \
        -o jsonpath='{.spec.policyTypes[*]}' 2>/dev/null || echo "")
    [[ " $types " == *" Ingress "* ]]
    [[ " $types " == *" Egress "* ]]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 6: Application ports enforced inside the namespace (probe pod)
# ══════════════════════════════════════════════════════════════════════════════

@test "6.1 a register pod reaches Irmin on its application port" {
    local out="${BATS_TEST_TMPDIR}/irmin-8080"
    register_probe netiso-probe GET http://irmin.register.svc.cluster.local:8080/ "$out" \
        || skip "probe pod did not complete"
    # Any HTTP status proves the connection was admitted.
    [ "$(register_probe_status "$out")" != "000" ]
}

@test "6.2 a register pod cannot reach Irmin on another port (check V-7)" {
    local ip out="${BATS_TEST_TMPDIR}/irmin-9999"
    ip=$(pod_ip register "app.kubernetes.io/name=irmin")
    [ -n "$ip" ] || skip "no irmin pod found"
    register_probe netiso-probe GET "http://${ip}:9999/" "$out" || skip "probe pod did not complete"
    # 28 is a timeout: Cilium dropped the packet. 7 would be a refusal from the
    # pod, meaning the connection was admitted and nothing listened.
    [ "$(register_probe_exit "$out")" = "28" ]
}

@test "6.3 a register pod cannot call the register application" {
    local out="${BATS_TEST_TMPDIR}/register-8090"
    register_probe netiso-probe GET /health "$out" || skip "probe pod did not complete"
    # Only the edge proxy may call register. The probe carries register's label,
    # and register has no egress rule to itself.
    [ "$(register_probe_exit "$out")" = "28" ]
}
```

The suite gains `load "helpers/register-probe"` and `teardown() { register_probe_delete netiso-probe 2>/dev/null || true; }`. Check V-7 in §7 names test 6.2.

#### `tests/bats/health-probes.bats`

Test 1.1, `ASSURANCE-D1`, checks that every probed pod in a mesh-enrolled namespace has a rule admitting `169.254.7.127/32`. With no enrolled namespace it would skip. It is retired together with the rule it checks, `ASSURANCE-P1a` in `argocd.yaml`, subject to check V-4. The helper `uncovered_probes` goes with it. Kept unchanged: 1.2, 2.1 to 2.4, 3.1 to 3.3, 4.1 to 4.3, except that 2.1, 3.2 and 4.1 read OPA's pods and Service with `kubectl -n opa-system` (EGC-D-10), and 1.2's list of project namespaces gains `opa-system`. 1.2 is the test that fails if probes stop arriving. The header comment states that kubelet probes now arrive from the node, which Cilium admits to local pods by default.

If V-4 fails, the `fromEntities: [host]` rule that §3.3 then adds carries the marker `ASSURANCE-P1a`, and test 1.1 is rewritten to check that rule over the same population of pods.

#### `tests/bats/pod-security.bats`

Kept unchanged: every test, except that 3.1 reads OPA's pod with `kubectl -n opa-system` (EGC-D-10). Groups 2 and 4 already select every pod in `register`, so they cover the proxy pod. Group 5 gains two tests after 5.2 (EGC-D-15). The platform module creates `register` and `opa-system` without labels, so these fail rather than skip when the namespaces chart has not labelled them:

```bash
# The platform module creates register and opa-system without labels, and the
# namespaces chart labels them, so these two fail rather than skip.
@test "5.3 register, opa-system and envoy-gateway-system enforce the restricted Pod Security level" {
    local ns level
    for ns in register opa-system envoy-gateway-system; do
        level=$(kubectl get namespace "$ns" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')
        [ "$level" = "restricted" ] || { echo "$ns enforces '${level}'" >&2; false; }
    done
}

@test "5.4 LimitRange exists in opa-system namespace" {
    kubectl -n opa-system get limitrange default-limits -o name
}
```

One group is added, checking V-5:

```bash
# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 6: The edge proxy runs under the restricted level (check V-5)
# ══════════════════════════════════════════════════════════════════════════════

@test "6.1 the edge proxy pod is running in the register namespace" {
    local count
    count=$(kubectl -n register get pods \
        -l gateway.envoyproxy.io/owning-gateway-name=register-ingress \
        --field-selector=status.phase=Running -o name 2>/dev/null | wc -l)
    [ "$count" -gt 0 ]
}

@test "6.2 no pod creation in register, opa-system or envoy-gateway-system was refused by Pod Security" {
    local ns events
    for ns in register opa-system envoy-gateway-system; do
        events=$(kubectl -n "$ns" get events --field-selector reason=FailedCreate \
            -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null | grep -c 'violates PodSecurity' || true)
        [ "$events" = "0" ] || { echo "PodSecurity refusals in $ns" >&2; false; }
    done
}

@test "6.3 the edge proxy pod declares the RuntimeDefault seccomp profile itself (EGC-D-7)" {
    local profile
    profile=$(kubectl -n register get pods \
        -l gateway.envoyproxy.io/owning-gateway-name=register-ingress \
        -o jsonpath='{.items[0].spec.securityContext.seccompProfile.type}' 2>/dev/null)
    [ "$profile" = "RuntimeDefault" ]
}

@test "6.4 no admission controller mutates pods in register" {
    [ -z "$(kubectl get mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno)" ]
    ! kubectl get namespace kyverno >/dev/null 2>&1
}
```

With Kyverno removed, 6.3 passes only because the `EnvoyProxy` of §3.2 sets the profile, and 6.2 fails if a pod is created without one.

#### `tests/bats/edge-routing.bats` (new)

The suite checks EGC-D-9 over the ingress. Its first test is the one ADR-INFRA-007 §2 names: it compares the API paths in the frontend image's nginx configuration with the paths the edge sends to register. The image writes that configuration to `/tmp/nginx.conf` at start (`docker-entrypoint-frontend.sh` in register's `containers/prod/Dockerfile.frontend-prod`), and its base image `nginx:1.27.5-alpine-slim` has `cat`. A prefix `location` names an API path. The `location /` fallback, the regular-expression location for static assets and `location = /config.json`, which nginx serves itself, do not.

```bash
#!/usr/bin/env bats
# ──────────────────────────────────────────────────────────────────────────────
# Regression tests: which backend the edge proxy sends a request to
#
# The edge sends API calls to the register server and everything else to the
# frontend (ADR-INFRA-007 §2). The list of API paths also exists in the
# frontend image's nginx configuration, which Docker Compose uses; group 1
# fails when the two lists differ. Group 4 checks that the SPA's own files load
# without a token (ADR-INFRA-007 §3).
#
# Prerequisites: kubectl configured against a live cluster; the edge reachable
# at INGRESS.
#
# Run:   bats tests/bats/edge-routing.bats
# ──────────────────────────────────────────────────────────────────────────────

setup() {
    INGRESS="${INGRESS:-https://localhost:8443}"
    # 22 characters of [A-Za-z0-9_-]: the shape of a workspace key, so register
    # decodes it and answers that no workspace holds it.
    PROBE_KEY="AAAAAAAAAAAAAAAAAAAAAA"
}

require_ingress() {
    curl -sk --connect-timeout 5 -o /dev/null "${INGRESS}/health" 2>/dev/null \
        || skip "edge not reachable at ${INGRESS}"
}

# nginx_api_paths — the paths the frontend image's nginx proxies to register.
nginx_api_paths() {
    kubectl -n register exec deploy/frontend -- cat /tmp/nginx.conf 2>/dev/null \
        | sed -n 's/^[[:space:]]*location[[:space:]][[:space:]]*\(\/[^[:space:]{]*\).*/\1/p' \
        | grep -v -x '/' | sort -u
}

# edge_register_paths — the path values of every route rule whose backend is register.
edge_register_paths() {
    kubectl -n register get httproute -o json 2>/dev/null | jq -r '
        .items[].spec.rules[]
        | select(any(.backendRefs[]?; .name == "register"))
        | .matches[].path.value' | sort -u
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 1: the edge and the frontend image agree on the API paths
# ══════════════════════════════════════════════════════════════════════════════

@test "1.1 every API path in the frontend's nginx configuration is routed to register (check V-20)" {
    local nginx edge missing
    nginx=$(nginx_api_paths)
    [ -n "$nginx" ] || skip "could not read /tmp/nginx.conf from the frontend pod"
    edge=$(edge_register_paths)
    missing=$(comm -23 <(echo "$nginx") <(echo "$edge"))
    # A path listed here reaches nginx in the cluster, and nginx cannot reach register.
    [ -z "$missing" ] || { echo "routed to the frontend, proxied by nginx: $missing" >&2; false; }
}

@test "1.2 every path the edge routes to register is an API path in the frontend's nginx configuration" {
    local nginx edge extra
    nginx=$(nginx_api_paths)
    [ -n "$nginx" ] || skip "could not read /tmp/nginx.conf from the frontend pod"
    edge=$(edge_register_paths)
    extra=$(comm -13 <(echo "$nginx") <(echo "$edge"))
    # A path listed here behaves differently in Docker Compose, where nginx serves it.
    [ -z "$extra" ] || { echo "routed to register, served by nginx in Compose: $extra" >&2; false; }
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 2: the Accept rule on capability URLs
# ══════════════════════════════════════════════════════════════════════════════

@test "2.1 a browser opening /w/… gets the SPA shell" {
    require_ingress
    local body
    body=$(curl -sk --max-time 10 -H 'Accept: text/html,application/xhtml+xml,*/*;q=0.8' \
        "${INGRESS}/w/${PROBE_KEY}" 2>/dev/null || echo "")
    echo "$body" | grep -qi '<html'
}

@test "2.2 a call to /w/… without text/html reaches register, not nginx" {
    require_ingress
    local type
    type=$(curl -sk --max-time 10 -o /dev/null -w '%{content_type}' \
        -H 'Accept: application/json' -H 'X-Branch: main' \
        "${INGRESS}/w/${PROBE_KEY}/risk-trees" 2>/dev/null || echo "")
    # Register answers an unknown key with a JSON error body. nginx would
    # answer with HTML, or with a 502 once Cilium drops its connection.
    [[ "$type" == application/json* ]]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 3: the frontend cannot reach register
# ══════════════════════════════════════════════════════════════════════════════

@test "3.1 the frontend pod's connection to register is dropped" {
    run kubectl -n register exec deploy/frontend -- \
        wget -q -T 5 -O /dev/null http://register.register.svc.cluster.local:8090/health
    # busybox wget exits non-zero on a timeout; register would answer /health.
    [ "$status" -ne 0 ]
}
```

`edge-routing.bats` joins the suites `tests/run-regression.sh` runs in strict mode.

`edge-routing.bats` gains group 4, the static route of EGC-D-20 over the ingress:

```bash
# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 4: the SPA's own files need no token
# ══════════════════════════════════════════════════════════════════════════════

@test "4.1 the SPA shell and /config.json load without a token" {
    require_ingress
    [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "${INGRESS}/")" = "200" ]
    [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "${INGRESS}/config.json")" = "200" ]
}

@test "4.2 every bundle the shell names under /assets/ loads without a token" {
    require_ingress
    local assets a
    assets=$(curl -sk --max-time 10 "${INGRESS}/" | grep -o '/assets/[^"]*' | sort -u)
    [ -n "$assets" ] || skip "the shell names no /assets/ file"
    for a in $assets; do
        [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "${INGRESS}${a}")" = "200" ] \
            || { echo "not served without a token: $a" >&2; false; }
    done
}

@test "4.3 a request other than GET to / still needs a token" {
    require_ingress
    [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 -X POST "${INGRESS}/")" = "401" ]
}
```

`header-security.bats` test 1.3 names `register-static` in its list of SecurityPolicies, so the four policies are checked as accepted.

#### `tests/bats/spicedb.bats`

Comments only. Line 9's "the ambient mesh (HBONE 15008) with preshared-key auth" becomes "the register→SpiceDB rules on port 8080 with preshared-key auth". Group 3's heading becomes "Live reachability under default-deny (probe pod)". In 3.2 the sentence about HBONE becomes "curl exit 28 (timeout, empty log) would mean `allow-egress-spicedb` or `allow-ingress-spicedb-from-register` no longer admits the call".

#### `tests/bats/encryption.bats` (new; replaces `mtls-enforcement.bats`)

```bash
#!/usr/bin/env bats
# ──────────────────────────────────────────────────────────────────────────────
# Regression tests: encryption and datapath of the cluster network
#
# Cilium replaces kube-proxy, and its WireGuard setting is on (ADR-INFRA-018).
# WireGuard encrypts only traffic between nodes. The cluster has one node, so
# it encrypts no connection and is not a security control.
#
# Prerequisites: kubectl configured against a live cluster.
#
# Run:   bats tests/bats/encryption.bats
# ──────────────────────────────────────────────────────────────────────────────

# cilium_dbg <args…> runs the Cilium agent's own diagnostic command.
cilium_dbg() {
    kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg "$@" 2>/dev/null
}

@test "1.1 Cilium's WireGuard setting is on (check V-8)" {
    cilium_dbg encrypt status | grep -q 'Encryption: *Wireguard'
}

@test "1.2 Cilium replaces kube-proxy (check V-6)" {
    cilium_dbg status | grep -Eq 'KubeProxyReplacement: *True'
}

@test "1.3 no Istio control plane or data plane remains" {
    run kubectl get namespace istio-system
    [[ "$output" == *'"istio-system" not found'* ]]
    crds="$(kubectl get crd -o name)"
    [ -z "$(grep '\.istio\.io$' <<<"$crds")" ]
}

@test "1.4 no namespace carries the ambient enrollment label" {
    enrolled="$(kubectl get ns -l istio.io/dataplane-mode -o name)"
    [ -z "$enrolled" ]
}
```

`mtls-enforcement.bats` asserted STRICT PeerAuthentication in three namespaces, the absence of PERMISSIVE exceptions and ztunnel capture. None of those resources exists after this plan. The property they stood for, encrypted pod-to-pod traffic, is checked by 1.1 for traffic between nodes, and PLAN-TLS extends this suite for each connection.

### 3.10 Other files

Each change below is to comments, or to a script with no mesh left to act on.

`tests/opa/allow_test.rego`: three comments. Line 2 becomes "Tests the coarse role gate policy that Envoy Gateway calls through external authorization (proxy → OPA)." Lines 34–35 say the helper serialises roles to JSON, matching the header the token filter writes (check V-2). The Group 9 heading becomes "Header-based input (primary path — x-user-roles written by the token filter)".

`scripts/post-sleep-recover.sh`: failure mode 1 (SPIFFE certificate expiry) and step 2 (`kubectl -n istio-system rollout restart daemonset/ztunnel`) are deleted. The remaining failure modes and steps are renumbered. Step 4's comment becomes "Give Cilium time to re-establish its endpoints". The summary's `--- Istio system ---` section becomes:

```bash
echo "--- Envoy Gateway ---"
kubectl -n envoy-gateway-system get pods 2>/dev/null
kubectl -n register get pods -l gateway.envoyproxy.io/owning-gateway-name=register-ingress 2>/dev/null
```

The `infra-dev` skill's "Post-Sleep Recovery" section loses its waypoint commands and gains the last line above.

`infra/k8s/kyverno/inject-seccomp-profile.yaml` and `tests/conftest/policy/kyvernopolicy.rego` are deleted (EGC-D-7). In `tests/run-regression.sh` the conftest target list loses the two lines `# Kyverno ClusterPolicy: validates failurePolicy=Ignore, seccomp mutation (ADR-INFRA-008)` and `"${ROOT_DIR}/infra/k8s/kyverno/inject-seccomp-profile.yaml"`.

Comments in the charts, each rewritten to state what holds without the mesh:

| File | Passage | Becomes |
|---|---|---|
| `infra/helm/frontend/templates/deployment.yaml` | "The Istio Gateway terminates TLS and forwards all traffic here" | "The Envoy Gateway proxy terminates TLS and forwards file requests and browser navigation here. API calls go from the proxy to register." |
| `infra/helm/frontend/templates/service.yaml` | "the Istio Gateway (and kubectl port-forward…)" | "the Envoy Gateway proxy (and kubectl port-forward…)" |
| `infra/helm/keycloak/templates/deployment.yaml` | start-dev comment: "TLS is terminated at the Istio Gateway" | "TLS is terminated at the Envoy Gateway proxy" |
| same | `sslmode=disable` comment: "ztunnel already provides mTLS…" | "sslmode=disable: the connection is not encrypted (ADR-INFRA-018 §5)." |
| same | "Keycloak runs behind the Istio Gateway / waypoint." | "Keycloak runs behind the Envoy Gateway proxy." |
| `infra/helm/keycloak/values.yaml` | "Must match spec.jwtRules[].issuer in request-authentication.yaml … the waypoint rejects every token" | "Must match `spec.jwt.providers[].issuer` in the SecurityPolicies of `infra/k8s/gateway/` … the proxy rejects every token" |
| same | "See the ISSUER-SYNC annotation in request-authentication.yaml." and the two later "waypoint" words | "See the issuer-sync annotation on those SecurityPolicies." and "proxy" |
| `infra/helm/opa/Chart.yaml` | "at the Istio waypoint" | "at the Envoy Gateway proxy" |
| `infra/helm/opa/templates/deployment.yaml` | "The waypoint calls OPA over gRPC" | "The Envoy Gateway proxy calls OPA over gRPC" |
| same | "Pod Security — restricted profile (same as rest of register namespace)" | "Pod Security — restricted profile, which the opa-system namespace enforces" |
| `infra/helm/opa/templates/service.yaml` | "the waypoint reaches OPA…; only the waypoint (in the same namespace) calls this" | "the edge proxy reaches OPA…; only the edge proxy pods in register call this, across namespaces" |
| `infra/helm/opa/values.yaml` | "the waypoint calls this" | "the edge proxy calls this" |
| `infra/helm/register/values.yaml` | `healthPort` comment on STRICT mTLS and ztunnel | "Dedicated kubelet health-probe port (REGISTER_HEALTH_PORT). The kubelet reaches it from the node." |
| same | "Ingress via Istio Gateway" | "Unused: the Envoy Gateway in infra/k8s/gateway/ is the ingress" |
| same | `IRMIN_HEALTHCHECK_BUDGET` comment on ztunnel programming | the same budget and value, with the reason restated: ArgoCD's sync waves wait for NetworkPolicy objects to be synced, not for Cilium to have programmed them |
| same | `SPICEDB_URL` comment: "the ambient mesh (HBONE mTLS) provides encryption; MeshServiceUrl accepts http" | "Plain HTTP in-cluster: the connection is not encrypted (ADR-INFRA-018 §5)." |
| same | the block that begins "DB_* variables are NOT included here" | replaced by the PostgreSQL entries of §3.12 |
| `infra/helm/spicedb/templates/deployment.yaml` | probe comment from "the mesh. The HTTP probe passes under STRICT…" to "ADR-INFRA-004 §4)." | "The kubelet probes it from the node." The sentence about the retired gRPC probe stays. |
| `infra/k8s/network-policy/infra.yaml` | the comments on the PostgreSQL, Keycloak and SpiceDB rules from register: "(via the waypoint)" and, three times, "(irmin, frontend, OPA, waypoint)" | "(irmin, frontend, the edge proxy)". OPA is in `opa-system` |
| `infra/k8s/network-policy/register.yaml` | the file's comments on the tunnel, the waypoint and ztunnel | rewritten with each rule they describe. The kept rules' comments state the port they enforce. |

`README.md`, `docs/WORKING-INSTRUCTIONS.md` and `docs/tutorial-paths/overlay-ghcr.md` are rewritten in phase 6 with the rest of the documentation set.

**BATS runner.** `tests/bats/run-suites.sh` (new) runs the named suites against the local cluster, so each phase runs the suites it names without the static phases of `tests/run-regression.sh`. It checks the API server and the disk-pressure taint first, because either one fails every suite for a reason that is not the suite's:

```bash
#!/usr/bin/env bash
# Runs the named BATS suites against the local k3d cluster.
#
#   tests/bats/run-suites.sh encryption               tests/bats/encryption.bats only
#   tests/bats/run-suites.sh encryption edge-routing  those two, in that order
#   tests/bats/run-suites.sh all                      every suite in tests/bats/
#
# A suite is named by its file name without .bats. KUBECONFIG defaults to the
# kubeconfig the local Terraform apply writes. Before any suite starts, the
# script checks that the API server answers and that no node carries the
# disk-pressure taint, because either one fails every suite for a reason that
# is not the suite's. It stops at the first failing suite.
set -euo pipefail

cd "$(dirname "$0")/../.."

export KUBECONFIG="${KUBECONFIG:-infra/terraform/envs/local/kubeconfig.yaml}"

suites=()
for arg in "$@"; do
  case "$arg" in
    all) suites+=(tests/bats/*.bats) ;;
    *)
      if [ ! -f "tests/bats/$arg.bats" ]; then
        echo "unknown suite: $arg (a file name in tests/bats/ without .bats, or all)" >&2
        exit 2
      fi
      suites+=("tests/bats/$arg.bats") ;;
  esac
done
if [ "${#suites[@]}" -eq 0 ]; then
  echo "name at least one suite, or all" >&2
  exit 2
fi

echo "==> checking the cluster at $KUBECONFIG"
if ! kubectl version --request-timeout=5s >/dev/null; then
  echo "the API server does not answer; is the cluster up?" >&2
  exit 2
fi
pressured="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.taints[*].key}{"\n"}{end}' | grep node.kubernetes.io/disk-pressure || true)"
if [ -n "$pressured" ]; then
  echo "a node carries node.kubernetes.io/disk-pressure: $pressured" >&2
  echo "free disk space first: docs/DISK-SPACE.md" >&2
  exit 2
fi

for suite in "${suites[@]}"; do
  echo "==> running $suite"
  bats "$suite"
done
```

`infra-dev`'s "Bats" section gains `tests/bats/run-suites.sh <suite…|all>` as the way to run suites against the local cluster.

### 3.11 Recorded, not built: one Irmin store per register instance

This plan runs one register pod and one Irmin pod. This section records an arrangement for several register instances, so that the question need not be worked out again. Nothing in this plan's phases, inventory or checks implements it.

**The arrangement.** Register instance N uses Irmin instance N and no other. Two properties are wanted. An instance is configured with one Irmin address and holds no other. The network refuses a connection from an instance to any Irmin pod except its own.

**The parts it uses.**

- Irmin is already a StatefulSet behind a headless Service (`clusterIP: None` in `infra/helm/irmin/templates/service.yaml`, `serviceName` in `statefulset.yaml`). A headless Service gives each pod its own DNS name, so `irmin-0.irmin.register.svc.cluster.local` names one pod. Port 8080 is Irmin's container port in that chart.
- Register becomes a StatefulSet, so its pods are named `register-0`, `register-1` and so on. It is a Deployment today.
- `IRMIN_URL` is one value in `infra/helm/register/values.yaml` today. Each pod needs its own. Kubernetes labels a StatefulSet pod with its ordinal as `apps.kubernetes.io/pod-index`. The pod reads that label into an environment variable, and `IRMIN_URL` is composed from it. Not run on this cluster. The alternative is one Deployment per instance, each with its own value.
- Kubernetes labels each StatefulSet pod with its name as `statefulset.kubernetes.io/pod-name`. One CiliumNetworkPolicy per pair selects `irmin-N` by that label and admits port 8080 only from the pod labelled `register-N`. The egress rule of `register-N` names the same pair.

**What the arrangement does not settle.** It fixes which store an instance uses. It does not fix which instance a request reaches. Four things remain, and all four are found in the register repository's code as of 2026-11-17.

1. Workspace creation carries no key. `POST /workspaces` generates the key and writes the first tree in one request, so the first tree lands in the store of whichever instance received it. A later request for that key must reach the same instance.
2. The workspace record must be shared. Register's workspace store defaults to `in-memory` (`modules/server/src/main/resources/application.conf`), and `infra/helm/register/values.yaml` does not set `REGISTER_WORKSPACE_STORE_BACKEND`. An in-memory record exists only in the instance that created it. EGC-D-8 moves the record to PostgreSQL (§3.12), which settles this item.
3. Key rotation replaces the key. `POST /w/{key}/rotate` generates a new key for the same workspace. Irmin data is addressed by the workspace's internal identifier, which does not change. A router that hashes the key sends the new key to an instance chosen independently of the old one.
4. Expiry teardown runs in every instance against its own store. Register's `docs/dev/plans/PLAN-NGINX-WORKSPACE-ROUTING.md` names this "owned teardown" and lists it as a prerequisite.

The edge can keep one key on one instance with a `BackendTrafficPolicy` of type `ConsistentHash` on a header. Envoy Gateway v1.8.6 offers the hash types `SourceIP`, `Header`, `Headers`, `Cookie` and `QueryParams` (`api/v1alpha1/loadbalancer_types.go`), and none of them reads a path segment. The key would be copied from the path into a header by a Lua script in an `EnvoyExtensionPolicy` attached to the `/w/` route. Not run on a cluster. That gives affinity while the set of register pods is unchanged. It does not give a fixed assignment of a key to an instance, which items 1, 3 and 4 need.

**Two ideas raised on 2026-11-17, neither designed.**

- Creation in two requests removes item 1. `POST /workspaces` would create the record and return the key without writing a tree. The first tree would then be written by `POST /w/{key}/trees`, which register already serves and which carries the key. The first request changes its request and response shape, which is the register repository's to rule. It needs item 2 settled, which EGC-D-8 does.
- Items 3 and 4 need a component that holds the assignment of a workspace to an instance, placed in front of the register instances. The archived design names such a component "Resolver". The assignment is stored with the workspace record and looked up by the key's digest. It is not computed from the key. Rotation replaces the digest on the record and leaves the assignment as it was, so a rotated workspace stays on its instance and no tree is moved. Trees would have to be moved only to rebalance instances. Whether Irmin can move a workspace's trees to another store with their history has not been checked.

**What a Resolver changes at the edge.** Nothing in the edge resources of §3.2. An `HTTPRoute` rule names a Service and a port, and the edge does not see what answers behind that Service. With one register instance the Service `register` selects the register pod. With a Resolver the same Service name selects the Resolver pods, and the Resolver forwards to the instance it looked up. Two things do change outside the edge resources. The Cilium rule that admits port 8090 from the edge proxy pods then protects the Resolver, and each register instance admits the Resolver only. The Resolver also forwards the identity headers, so it joins the edge proxy as a pod the register server must trust for `x-user-id`. That is the position ADR-INFRA-007 §1 removes the frontend pod from, and a design with a Resolver has to answer it.

### 3.12 Workspace records in PostgreSQL

EGC-D-8 rules that the cluster stores the workspace record in PostgreSQL. A workspace record holds the digest of the workspace key, the expiry times and the identifiers of the workspace's trees. Today the cluster keeps the trees in Irmin and the record in the register pod's memory, so a restart of that pod loses every record and leaves the trees in Irmin with nothing pointing at them.

Each item below was checked against the two repositories on 2026-11-17. The variable names are those of `modules/server/src/main/resources/application.conf` in the register repository. The database name `register` and the user `register_app` are those of register's `docker-compose.yml`, so Compose and the cluster name the same role.

**Register's environment.** In `infra/helm/register/values.yaml` the block that begins `# DB_* variables are NOT included here.` is replaced by these entries in `env`:

```yaml
  # Workspace records — key digest, expiry, tree list — in PostgreSQL. The
  # in-memory default loses every record when the pod restarts, while the
  # trees stay in Irmin. Plain connection: it is not encrypted
  # (ADR-INFRA-018 §5).
  - name: REGISTER_WORKSPACE_STORE_BACKEND
    value: "postgres"
  - name: REGISTER_DB_HOST
    value: "postgresql.infra.svc.cluster.local"
  - name: REGISTER_DB_NAME
    value: "register"
  - name: REGISTER_DB_USER
    value: "register_app"
  # The role's own password, never the superuser's (ADR-INFRA-006).
  - name: REGISTER_DB_PASSWORD
    valueFrom:
      secretKeyRef:
        name: register-db-credentials
        key: password
  # Register runs its schema migrations at start, as the database's owner.
  - name: REGISTER_FLYWAY_URL
    value: "jdbc:postgresql://postgresql.infra.svc.cluster.local:5432/register"
```

`REGISTER_DB_PORT` keeps its default of 5432, which is PostgreSQL's port. `REGISTER_FLYWAY_MIGRATIONS_LOCATION` is set in the register image (`Dockerfile.register-prod`). The chart's Deployment writes `.Values.env` with `toYaml`, so a `valueFrom` entry needs no template change.

**The database and its role.** The PostgreSQL release creates only Keycloak's database (`auth.username` and `auth.database` in `infra/argocd/apps/postgresql.yaml`). Register's is created by a Job in the `infra` namespace, in the form of SpiceDB's `db-init-job.yaml`. The Job runs in `infra` because it connects as the superuser, whose Secret `postgres-credentials` must not be copied into `register` (ADR-INFRA-006). The register chart deploys into `register`, so the Job is a chart of its own, `infra/helm/register-db/` (new), applied by the Application of §3.7. It sets the role's password on every run, so rotating the password is a change to the two Secrets followed by a sync.

```yaml
# infra/helm/register-db/Chart.yaml  (new)
apiVersion: v2
name: register-db
description: Creates register's PostgreSQL database and its login role. Managed by ArgoCD — do not apply manually.
type: application
version: 0.1.0
```

```yaml
# infra/helm/register-db/values.yaml  (new)
# The same psql image as SpiceDB's db-init Job, already pinned and approved
# (infra/helm/spicedb/values.yaml, ADR-INFRA-012).
image:
  repository: bitnami/postgresql
  digest: "sha256:e93732718bf7fafa61a04abaa437fc601c80a791857105fd6fca18407b5725c9"

postgresHost: postgresql.infra.svc.cluster.local
superuserSecretName: postgres-credentials
superuserPasswordKey: postgres-password
roleSecretName: register-db-credentials
database: register
role: register_app
```

```yaml
# infra/helm/register-db/templates/db-init-job.yaml  (new)
# Creates register's database and login role before register starts, and sets
# the role's password on every run. Connects as the PostgreSQL superuser, so it
# runs in infra, where that Secret is. The SQL is idempotent.
#
# Prerequisites, both applied by hand before ArgoCD syncs this chart:
#   sops --decrypt infra/secrets/postgres.enc.yaml | kubectl apply -f -
#   sops --decrypt infra/secrets/register-db-init.enc.yaml | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: register-db-init
  namespace: {{ .Release.Namespace }}
  labels:
    app.kubernetes.io/name: register-db
    app.kubernetes.io/component: db-init
  annotations:
    helm.sh/hook: pre-install,pre-upgrade
    helm.sh/hook-delete-policy: hook-succeeded
spec:
  backoffLimit: 3
  template:
    metadata:
      labels:
        app.kubernetes.io/name: register-db
        app.kubernetes.io/component: db-init
    spec:
      # psql only; the Job never calls the Kubernetes API.
      automountServiceAccountToken: false
      restartPolicy: OnFailure
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: db-init
          image: "{{ .Values.image.repository }}@{{ .Values.image.digest }}"
          imagePullPolicy: IfNotPresent
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: false   # psql writes to /tmp
            capabilities:
              drop: ["ALL"]
          env:
            - name: PGPASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ .Values.superuserSecretName }}
                  key: {{ .Values.superuserPasswordKey }}
            - name: ROLE_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ .Values.roleSecretName }}
                  key: password
          command:
            - sh
            - -euc
            - |
              # \gexec runs only when psql reads the script from stdin, not from -c.
              printf '%s\n' \
                "SELECT format('CREATE ROLE %I WITH LOGIN', '{{ .Values.role }}')" \
                "WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '{{ .Values.role }}')" \
                '\gexec' \
                | psql -h {{ .Values.postgresHost }} -U postgres
              printf '%s\n' "ALTER ROLE {{ .Values.role }} WITH PASSWORD :'ROLE_PASS';" \
                | psql -h {{ .Values.postgresHost }} -U postgres -v ROLE_PASS="$ROLE_PASSWORD"
              printf '%s\n' \
                "SELECT format('CREATE DATABASE %I OWNER %I', '{{ .Values.database }}', '{{ .Values.role }}')" \
                "WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '{{ .Values.database }}')" \
                '\gexec' \
                | psql -h {{ .Values.postgresHost }} -U postgres
              psql -h {{ .Values.postgresHost }} -U postgres \
                -c "ALTER DATABASE {{ .Values.database }} OWNER TO {{ .Values.role }};"
```

The Job's pod carries no label the `infra` NetworkPolicies select, so it needs an egress rule to PostgreSQL and the PostgreSQL pod an ingress rule from it. SpiceDB's db-init Job carries `app.kubernetes.io/name: spicedb`, so `allow-egress-spicedb-to-postgres` already covers it. Two rules are added to `infra/k8s/network-policy/infra.yaml`:

```yaml
# Allow register's db-init Job to create register's database and role.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-egress-register-db-to-postgres
  namespace: infra
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: register-db
  policyTypes:
    - Egress
  egress:
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: postgresql
      ports:
        - protocol: TCP
          port: 5432
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ingress-postgres-from-register-db
  namespace: infra
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: postgresql
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: register-db
      ports:
        - protocol: TCP
          port: 5432
```

**Two secrets.** Both hold the same password, one per namespace (ADR-INFRA-006). They are written as below, encrypted with `sops --encrypt` and committed only in encrypted form. The password is generated once, for example with `openssl rand -base64 32`.

```yaml
# infra/secrets/register-db.enc.yaml  (new; the plaintext before encryption)
apiVersion: v1
kind: Secret
metadata:
  name: register-db-credentials
  namespace: register
type: Opaque
stringData:
  password: <generated>
```

```yaml
# infra/secrets/register-db-init.enc.yaml  (new; the plaintext before encryption)
apiVersion: v1
kind: Secret
metadata:
  name: register-db-credentials
  namespace: infra
type: Opaque
stringData:
  password: <the same value>
```

**Network rules for register.** Both already exist: `allow-ingress-postgres-from-register` in `infra/k8s/network-policy/infra.yaml`, and `allow-egress-postgres` on port 5432 in `infra/k8s/network-policy/register.yaml`. This plan keeps them.

**Expiry.** The cluster keeps register's defaults, a lifetime of 72 hours and an idle timeout of 1 hour, because nothing in this plan calls for others. Register's Compose persistence file raises both to 120 hours for development. Setting `REGISTER_WORKSPACE_TTL` and `REGISTER_WORKSPACE_IDLE_TIMEOUT` in the values file changes that, and the call is reversible.

### 3.13 Platform versions (EGC-D-12)

Every platform component moves to the newest version that clears ADR-INFRA-012 §4 on 2026-11-17. §4 caps every period at 30 days and counts an update from the first release of the line moved to, with the pinned patch past the patch period from its own release. For T1 on 2026-11-17 that means a line first released on or before 2026-10-18 and a patch released on or before 2026-11-03. Every date below is the vendor's GitHub release date, read with `gh api repos/<owner>/<repo>/releases`.

| Component | Tier | From | To | Line first released | Pinned release | Newer, and why not |
|---|---|---|---|---|---|---|
| k3s (`k3d_image`, `k3s_version`) | T1 | v1.30.0+k3s1 | v1.36.6+k3s1 | 2026-05-06 | 2026-11-03 | 1.37 is outside every range below |
| Cilium chart | T1 | 1.17.0 | 1.20.4 | 2026-07-29 | 2026-10-23 | 1.20.5, released 2026-11-17 |
| Envoy Gateway chart | T1 | v1.8.6 | v1.9.3 | 2026-08-15 | 2026-10-26 | 1.10.0, released 2026-11-06; 1.9.4, released 2026-11-17 |
| cert-manager chart | T1 | 1.17.0 | v1.21.3 | 2026-07-08 | 2026-10-23 | none released |
| argo-cd chart (ArgoCD v3.5.5) | T1, major | 7.8.0 | 10.10.5 | major 10: 2026-06-26; 10.10: 2026-10-07 | 2026-10-15 | the 10.11 line, first released 2026-10-23 |
| argocd-image-updater chart (v1.3.1) | T1, major | 0.11.0 | 1.3.2 | major 1: 2025-11-11; 1.3: 2026-09-02 | 2026-10-12 | the 1.4 line, first released 2026-10-30 |
| Terraform Helm provider | T1, major | 2.17.0 | 3.3.0 | major 3: 2025-06-18; 3.3: 2026-09-02 | 2026-09-02 | none released |
| Terraform hcloud provider | T1 | 1.63.0 | 1.70.2 | 2026-10-05 | 2026-10-26 | none released |
| Terraform null provider | T4 | 3.3.0 | 3.3.2 | 2026-05-13 | 2026-09-10 | none released |
| Terraform cloudinit provider | T4 | 2.4.0 | 2.4.1 | 2026-05-13 | 2026-09-11 | none released |
| kubectl (`mise.toml`) | T4 | 1.31.0 | 1.36.6 | — | 2026-10-28 | 1.37 is outside the k3s minor ± 1 |
| argocd CLI (`mise.toml`) | T4 | 2.14.1 | 3.5.5 | — | 2026-10-12 | held to the server version the chart installs |

The Kubernetes ceiling is 1.36. Each of these lists 1.33 to 1.36 and no later version:
- the Envoy Gateway matrix, row v1.9: "v1.33, v1.34, v1.35, v1.36";
- `Documentation/network/kubernetes/compatibility.rst` at Cilium `v1.20.4`: "1.33, 1.34, 1.35, 1.36";
- the cert-manager releases page, row 1.21: "1.33 → 1.36".

The argo-cd chart at 10.10.5 declares `kubeVersion: ">=1.25.0-0"`.

**k3s.** `infra/terraform/envs/local/variables.tf`:

```hcl
# Vendor: K3s project / CNCF — https://github.com/k3s-io/k3s
# Security disclosure: https://github.com/k3s-io/k3s/security/policy
# Pinned: rancher/k3s:v1.36.6-k3s1, multi-architecture index digest
# Cooldown elapsed: line 1.36 released 2026-05-06 (≥ 30 days, T1 minor); patch v1.36.6+k3s1 released 2026-11-03 (≥ 14 days, T1 patch)
# Approved: ADR-INFRA-012. Reviewed: 2026-11-17
variable "k3d_image" {
  description = "k3s image k3d runs, pinned to match the Hetzner k3s version. Note the tag form: k3s '+' becomes '-' here (v1.36.6+k3s1 → rancher/k3s:v1.36.6-k3s1)."
  type        = string
  default     = "rancher/k3s:v1.36.6-k3s1@sha256:88d3fac10eb4a429d3c5275f4868fe4b13620f6bbca5bdb5dca0627ac76ae2a0"
}
```

The digest is the tag's multi-architecture index digest from Docker Hub (`hub.docker.com/v2/repositories/rancher/k3s/tags/v1.36.6-k3s1`, field `digest`), published 2026-11-03. The `tag@digest` form is pinned by its digest under ADR-INFRA-012 §3, and the tag is documentation. Whether `k3d cluster create --image` accepts that form is unverified, and the first apply settles it.

`infra/terraform/envs/hetzner/variables.tf` sets `default = "v1.36.6+k3s1"` on `k3s_version`, with the same approval record and `Pinned: v1.36.6+k3s1 (installed by INSTALL_K3S_VERSION)`.

The installer script is pinned too (ADR-INFRA-012 §3). `infra/terraform/envs/hetzner/cloud-init.yaml` no longer pipes `https://get.k3s.io` into `sh`. It fetches `install.sh` from the k3s repository at the `k3s_version` tag, checks its SHA-256 and stops on any error:

```yaml
  # Install k3s. /etc/rancher/k3s/config.yaml is read automatically.
  # The version and the installer's SHA-256 are injected by Terraform
  # templatefile(). The installer is install.sh from the k3s repository at the
  # pinned release tag, checked against its SHA-256 before it runs
  # (ADR-INFRA-012 §3).
  - |
    set -eu
    curl -sfL "https://raw.githubusercontent.com/k3s-io/k3s/${k3s_version}/install.sh" -o /root/k3s-install.sh
    echo "${k3s_install_sha256}  /root/k3s-install.sh" | sha256sum -c -
    INSTALL_K3S_VERSION="${k3s_version}" sh /root/k3s-install.sh
```

`infra/terraform/envs/hetzner/main.tf` passes `k3s_install_sha256 = var.k3s_install_sha256` to `templatefile()`, and `variables.tf` declares it after `k3s_version`:

```hcl
variable "k3s_install_sha256" {
  description = "SHA-256 of install.sh in the k3s repository at the k3s_version tag. Changes with k3s_version: curl -sfL https://raw.githubusercontent.com/k3s-io/k3s/<k3s_version>/install.sh | sha256sum"
  type        = string
  default     = "46177d4c99440b4c0311b67233823a8e8a2fc09693f6c89af1a7161e152fbfad"
}
```

The hash was computed on 2026-11-17 with the command in the description, for `v1.36.6+k3s1`.

**Chart versions.** In `infra/terraform/modules/platform/variables.tf` and in both env roots' `variables.tf` the defaults become `cilium_version = "1.20.4"`, `cert_manager_version = "v1.21.3"`, `argocd_version = "10.10.5"` and `argocd_image_updater_version = "1.3.2"`. Their approval records are the rows of ADR-INFRA-012 §7.

**Providers.** In `infra/terraform/envs/local/versions.tf`:

```hcl
    # Installs the platform Helm charts into the cluster — holds the kubeconfig
    # and applies CRDs/RBAC cluster-wide (ADR-INFRA-012 Tier-1).
    # Vendor: HashiCorp — https://github.com/hashicorp/terraform-provider-helm
    # Security disclosure: https://github.com/hashicorp/terraform-provider-helm/security/policy
    # Cooldown (T1, major + explicit review): major 3 released 2025-06-18, 3.3.0 released 2026-09-02 → adopted 2026-11-17 (76 days)
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    helm = {
      source  = "hashicorp/helm"
      version = "= 3.3.0"
    }
    # Backs the k3d cluster/registry lifecycle (create + destroy provisioners).
    # The provisioner scripts are authored in this repo; the provider itself is a
    # trivial utility (ADR-INFRA-012 Tier-4).
    # Vendor: HashiCorp — https://github.com/hashicorp/terraform-provider-null
    # Security disclosure: https://github.com/hashicorp/terraform-provider-null/security/policy
    # Cooldown (T4, patch): released 2026-09-10 → adopted 2026-11-17 (68 days)
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    null = {
      source  = "hashicorp/null"
      version = "= 3.3.2"
    }
```

`infra/terraform/envs/hetzner/versions.tf` carries the same two blocks, and two more:

```hcl
    # Creates the Hetzner Cloud VM, network, and firewall — holds the cloud API
    # token, so a compromised build has full project reach (ADR-INFRA-012 Tier-1).
    # Vendor: Hetzner Cloud GmbH — https://github.com/hetznercloud/terraform-provider-hcloud
    # Security disclosure: https://github.com/hetznercloud/terraform-provider-hcloud/security/policy
    # Cooldown (T1, minor): line 1.70 released 2026-10-05 (≥ 30 days), 1.70.2 released 2026-10-26 (≥ 14 days) → adopted 2026-11-17
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    hcloud = {
      source  = "hetznercloud/hcloud"
      version = "= 1.70.2"
    }
    # Renders the cloud-init template with dynamic values (k3s version). Handles no
    # credentials and touches nothing on the cluster (ADR-INFRA-012 Tier-4).
    # Vendor: HashiCorp — https://github.com/hashicorp/terraform-provider-cloudinit
    # Security disclosure: https://github.com/hashicorp/terraform-provider-cloudinit/security/policy
    # Cooldown (T4, patch): released 2026-09-11 → adopted 2026-11-17 (67 days)
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    cloudinit = {
      source  = "hashicorp/cloudinit"
      version = "= 2.4.1"
    }
```

`infra/terraform/modules/platform/versions.tf` pins `version = "= 3.3.0"` for `hashicorp/helm`. Each env root's `.terraform.lock.hcl` is regenerated by `terraform -chdir=infra/terraform/envs/<env> init -upgrade`, which the user runs, because it downloads the providers.

**Helm provider 3.x form.** The provider's `docs/guides/v3-upgrade-guide.md` at `v3.3.0` states that `set`, `set_list` and `set_sensitive` are "now a list of nested objects using `[ { ... } ]`", and that the provider's `kubernetes` block becomes an attribute. In both env roots' `main.tf`:

```hcl
provider "helm" {
  kubernetes = {
    config_path = local.kubeconfig_path
  }
}
```

In `infra/terraform/modules/platform/main.tf`, the Cilium release is the block of §3.3 and the Envoy Gateway release the block of §3.5, which sets only `values`. The other three releases:

```hcl
resource "helm_release" "cert_manager" {
  depends_on       = [helm_release.envoy_gateway]
  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.cert_manager_version
  namespace        = "cert-manager"
  create_namespace = true

  # Install cert-manager's CRDs (Certificate, ClusterIssuer, …) with the chart;
  # otherwise the chart's controllers reference types that do not yet exist.
  set = [
    { name = "crds.enabled", value = "true" },
  ]
}

resource "helm_release" "argocd" {
  depends_on       = [helm_release.cert_manager]
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.argocd_version
  namespace        = "argocd"
  create_namespace = true

  set = [
    { name = "configs.params.server\\.insecure", value = "true" },
    { name = "server.service.type", value = "ClusterIP" },
  ]
}

# Image Updater polls GHCR for new image digests and commits the updated tag
# back to git. ArgoCD then detects the commit and syncs the cluster. Its
# configuration is the ImageUpdater resource in infra/argocd/apps/. It is only
# active on GHCR image-repo points — a local-registry point leaves it idle.
resource "helm_release" "argocd_image_updater" {
  depends_on = [helm_release.argocd]
  name       = "argocd-image-updater"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argocd-image-updater"
  version    = var.argocd_image_updater_version
  namespace  = "argocd"
}
```

The `set` of `config.argocd.insecure` leaves the Image Updater release. The chart's `values.yaml` at `argocd-image-updater-1.3.2` has no `config.argocd` block, because Image Updater 1.x reads Applications through the Kubernetes API and not through the ArgoCD server.

**Image digests (EGC-D-14).** The module opens, after its header comment, with the digest of every image the platform charts deploy. Each digest is the one the vendor's registry serves for the tag at the chart version named beside it, read on 2026-11-17 from the registry's `Docker-Content-Digest` header, and each equals the digest the running pod pulled:

```hcl
locals {
  # The digest of every image the platform charts deploy, as the vendor's
  # registry serves the tag at the chart version named beside it. A chart pin
  # fixes the tag a chart writes, and the digest fixes the content behind that
  # tag (ADR-INFRA-012 §3). Each release refuses a chart version other than the
  # one its digests were read for, so a version bump also updates these.
  image_pins = {
    envoy_gateway = {
      chart = "v1.9.3"
      image = "v1.9.3@sha256:192fc9bdadb6d2462e8cf7bd702ce3dd9648f3310c6038787448a1f509b7cd9f"
    }
    cert_manager = {
      chart           = "v1.21.3"
      controller      = "sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc"
      webhook         = "sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458"
      cainjector      = "sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f"
      startupapicheck = "sha256:1c519d4afca1413d1e4ccd78bdc756184418ab55a34569a3b3de39d32f9974e1"
      acmesolver      = "sha256:c8c1225bb2fe8ab37a330b77f0d8c2ee6a41210fcb54fc07ca606ab9a022b8b7"
    }
    argocd = {
      chart  = "10.10.5"
      argocd = "v3.5.5@sha256:13db7b10db23283b1b36f855046602e18539a8a8204c9f6f039e8896c8897518"
      dex    = "v2.46.0@sha256:933fcd3f523338c847b88ef84a7145fb2fcb7b9917f08418612afeaaa2001777"
      redis  = "8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763"
    }
    argocd_image_updater = {
      chart = "1.3.2"
      image = "v1.3.1@sha256:a578e328e8cbc51badecddea26594247e6d808908d7da8ba127eeb5ac3725f7e"
    }
  }
}
```

Cilium is absent because its chart writes digests itself. Each of the three releases above gains a `lifecycle` block of the form shown for Envoy Gateway in §3.5, comparing its version variable with its `image_pins` entry's `chart`, and the values that carry the digests:

```hcl
  # helm_release "cert_manager", after its set
  # The chart renders "<repository>:<tag>@<digest>" and pulls by the digest.
  values = [yamlencode({
    image           = { digest = local.image_pins.cert_manager.controller }
    webhook         = { image = { digest = local.image_pins.cert_manager.webhook } }
    cainjector      = { image = { digest = local.image_pins.cert_manager.cainjector } }
    startupapicheck = { image = { digest = local.image_pins.cert_manager.startupapicheck } }
    acmesolver      = { image = { digest = local.image_pins.cert_manager.acmesolver } }
  })]

  # helm_release "argocd", after its set: the image keys, and the health check of EGC-D-15
  values = [yamlencode({
    # The chart writes "<repository>:<tag>", so a tag of "<tag>@<digest>" pulls
    # by the digest.
    global = { image = { tag = local.image_pins.argocd.argocd } }
    dex    = { image = { tag = local.image_pins.argocd.dex } }
    redis  = { image = { tag = local.image_pins.argocd.redis } }
    configs = {
      cm = {
        # ArgoCD assesses no health for an Application resource unless this
        # check is configured. With it, the root Application waits at each sync
        # wave until that wave's Applications are Healthy, so the namespaces
        # carry their Pod Security labels before any workload syncs. The script
        # is the one ArgoCD's operator manual gives for the app-of-apps pattern.
        "resource.customizations.health.argoproj.io_Application" = <<-EOT
          hs = {}
          hs.status = "Progressing"
          hs.message = ""
          if obj.status ~= nil then
            if obj.status.health ~= nil then
              hs.status = obj.status.health.status
              if obj.status.health.message ~= nil then
                hs.message = obj.status.health.message
              end
            end
          end
          return hs
        EOT
      }
    }
  })]

  # helm_release "argocd_image_updater", after its lifecycle block
  # The chart writes "<repository>:<tag>", so a tag of "<tag>@<digest>" pulls by
  # the digest.
  set = [
    { name = "image.tag", value = local.image_pins.argocd_image_updater.image },
  ]
```

How each chart builds the reference, read at the pinned version: cert-manager's `templates/_helpers.tpl` prints `":%s@%s"` of tag and digest; argo-cd's `templates/dex/deployment.yaml:74` and `templates/redis/deployment.yaml:64` join `repository:tag`, and `templates/argocd-server/deployment.yaml:73` joins the global repository with the default tag; the Image Updater's `templates/deployment.yaml:203` joins `repository:tag`. argo-cd also writes the tag into its version label through `regexReplaceAll "[^-A-Za-z0-9_.]"` in `templates/_common.tpl`, so the `@` and `:` of a digest become `-` there and the label stays valid.

**Image Updater configuration.** Image Updater 1.0 replaced its annotations with a custom resource. The v1.0.0 release notes list "Refactor argocd and registry-scanner modules to use CRD Spec instead of Annotations", and `docs/configuration/migration.md` at `v1.3.1` maps each annotation to a field. The chart installs the CRD (`templates/crd-imageupdaters.yaml`, `crds.install: true`). The resource lives with the Applications, so the root Application, in project `default`, applies it, and no AppProject whitelist changes.

```yaml
# infra/argocd/apps/image-updater.yaml  (new)
# Image Updater configuration for the register Application. Image Updater
# follows the digest of the main tag in GHCR and commits each new digest to
# this repository, so git records every image deployed.
apiVersion: argocd-image-updater.argoproj.io/v1alpha1
kind: ImageUpdater
metadata:
  name: register
  namespace: argocd
spec:
  applicationRefs:
    - namePattern: "register"
      images:
        - alias: "app"
          # Replace <org>/<image> with the actual GHCR path.
          imageName: "ghcr.io/<org>/<image>:main"
          commonUpdateSettings:
            # digest tracks the tag's digest, so a reused tag cannot roll the
            # deployment back without a commit.
            updateStrategy: "digest"
            # References the ghcr-image-updater Secret created at bootstrap.
            pullSecret: "secret:argocd/ghcr-image-updater#password"
          manifestTargets:
            helm:
              name: "image.repository"
              tag: "image.tag"
  writeBackConfig:
    method: "git"
    gitConfig:
      branch: "main"
```

The image name gains the tag `:main`. The `digest` strategy needs a tag to follow (`docs/basics/update-strategies.md` at `v1.3.1`: "The tag name to be inspected must be specified as a version constraint in the image list"), and the annotation's own comment named the main branch. `infra/argocd/apps/register.yaml` loses its `argocd-image-updater.argoproj.io/*` annotations and the comment block above them, and keeps its sync-wave annotation.

**Toolchain.** In `mise.toml`, kubectl becomes `"aqua:kubernetes/kubernetes/kubectl" = "1.36.6"`, with its comment "Pinned to v1.36.6 to stay within ±1 minor of the k3s the cluster runs (v1.36)." and the cooldown line `2026-10-28 → adopted 2026-11-17 (20 days ≥ 7, T4)`. The argocd CLI becomes `"aqua:argoproj/argo-cd" = "3.5.5"`, with its comment "Pinned to v3.5.5 to match the ArgoCD server the argo-cd Helm chart 10.10.5 installs (appVersion v3.5.5)." and the cooldown line `2026-10-12 → adopted 2026-11-17 (36 days ≥ 7, T4)`. `mise.lock` is regenerated by `mise lock`, which the user runs, because it fetches the release checksums.

**Explicit reviews of the three major updates.** ADR-INFRA-012 §4 requires an explicit review for a T1 major update.

*ArgoCD 2.14.1 → 3.5.5 (chart 7.8.0 → 10.10.5).* Read: `docs/operator-manual/upgrading/2.14-3.0.md` through `3.4-3.5.md` at `v3.5.5`. Each breaking change is listed below with whether it touches this repository. The repository was checked with `grep -rln "ApplicationSet\|ignoreDifferences\|argocd-cm\|argocd-rbac-cm\|repositories:\|kustomize" infra/ scripts/`, which matches only `infra/argocd/apps/kyverno.yaml`, a file phase 2 deletes.
- Fine-grained RBAC for `update`/`delete`, logs RBAC, and RBAC with Dex: no RBAC ConfigMap and no Dex configuration here. The bootstrap admin is unaffected.
- Default `resource.exclusions`, removed metrics, and ignored status fields: no exclusions configured and no metrics consumer.
- Removed legacy repository configuration in `argocd-cm`: the repository is registered with `argocd repo add`, which writes a Secret.
- `applyNestedSelectors`, hydration paths and the ApplicationSet CRD size: no ApplicationSet and no source hydrator.
- Annotation-based tracking by default: the cluster is created fresh, so nothing carries the label-based tracking.
- Cluster version format, event-listing methods, UI extensions and GnuPG verification: not used.
- Helm upgraded to 4.2.0 in 3.5: an OCI chart repository on plain HTTP needs `insecureOCIForceHttp`. None is used. ArgoCD 3.5 renders the local charts with Helm 4, while `helm lint` and `helm template` here run Helm 3.21.4 from `mise.toml`. The two can disagree on a chart. The phase 2 syncs are where the difference would show.

The chart's `configs.params` block and `server.service` key, which Terraform sets, exist in `charts/argo-cd/values.yaml` at `argo-cd-10.10.5`.

*Image Updater 0.11.0 → 1.3.2.* The annotations are replaced by the `ImageUpdater` resource above. The `config.argocd` values are removed. Image Updater still writes back to git and still reads the pull secret by reference.

*Helm provider 2.17.0 → 3.3.0.* The `set` lists and the `kubernetes` attribute above. The cluster is created again (below), so no Terraform state carries a 2.x resource into 3.x.

**Re-creating the cluster.** `null_resource.cluster` is replaced only when `cluster_name` or `kubeconfig_path` change, so a new `k3d_image` leaves the running cluster in place. The cluster from the first apply holds only the registry, k3s and Cilium. The user runs `terraform -chdir=infra/terraform/envs/local destroy` before the next apply. The destroy runs after `init -upgrade`, because the configuration is in the 3.x form, which an installed 2.17.0 provider refuses.

**PLAN-TLS.** Envoy Gateway v1.9.3's default proxy image is `docker.io/envoyproxy/envoy:distroless-v1.39.5@sha256:9d84a586119a27b50437dbb01eccd4722832741539b1ed53c8e9d6da6067a6e0` (`api/v1alpha1/shared_types.go`, `DefaultEnvoyProxyImage`). PLAN-TLS §4.6 pins the same image for the SpiceDB proxy, so the proxy and the edge run one Envoy release.

## 4. Phases

Each phase ends with a fresh local bring-up from Terraform and a green run of the suites that phase and the earlier ones name. A suite is rewritten in the phase that changes its subject, so no phase closes on a suite that still asserts Istio. There is no in-place migration. The current cluster is inventoried, torn down and recreated. Hetzner is not provisioned.

Each phase from 1 to 5 adds the steps of its fresh bring-up to `docs/plans/EGC-BRINGUP-LOG.md` (new) as it runs them (EGC-D-11). That record holds every step done by hand and not held in Terraform or ArgoCD: a Secret decrypted and applied, the ArgoCD bootstrap, an image pushed, the order of a first sync, and every recovery step with the failure that needed it. Each entry is the exact command, the output that shows it worked, and the phase that added it. The next phase's fresh bring-up follows the record as it stands, so every bring-up from phase 2 on also checks the steps recorded before it.

| Phase | Work | Done when |
|---|---|---|
| 0a | Write ADR-INFRA-018 (§5). Amend the records §5 lists. Update `.claude/skills/infra-adr-constraints/SKILL.md` for each of them, and the four other infra skills that name mesh resources. Archive ADR-INFRA-008 and amend ADR-INFRA-003, 012, 014 and 016 per EGC-D-7. Write `docs/plans/EGC-TEST-DISPOSITION.md` (new): one row for each rule in the four conftest policies this plan deletes and for each test in the BATS suites it deletes or rewrites, marked kept, moved to a named new test, or retired with its reason. Present that document and the AppProject whitelist change of phase 2 for approval. They are decision triggers 8 and 1 of the working protocol. Record the amendment of register's ADR-012 as a task in `register/docs/dev/TODO.md`. | records merged; the disposition and the whitelist change approved |
| 0b | Inventory the current cluster and remove it. Record `k3d cluster list`, `helm list -A`, `kubectl get ns`, `kubectl get crd \| grep -E 'istio\|gateway'`, `kubectl -n argocd get applications` and `terraform -chdir=infra/terraform/envs/local state list` in `docs/plans/EGC-PHASE-0B-INVENTORY.md` (new). Then `terraform -chdir=infra/terraform/envs/local destroy`, `k3d cluster delete` and `k3d registry delete` for what Terraform did not own, and `docker volume ls` for leftover volumes. | `k3d cluster list` is empty, `docker ps` shows no k3d container, the Terraform state is empty |
| 1 | Platform: the Terraform module per §3.5 and §3.3, with `opa-system` in Envoy Gateway's watch list, k3s without kube-proxy in both environments, `mise.toml` without istioctl, the namespaces chart without `meshEnroll` and without the `kyverno` entry, with the `opa-system` and `cert-manager` entries and the comments naming the watch list. The Hetzner installer fetched at the pinned tag and checked by SHA-256 (§3.13). `mtls-enforcement.bats` is replaced by `encryption.bats`, which asserts WireGuard here and is extended by PLAN-TLS. The versions, provider pins, Helm provider 3.x form, `ImageUpdater` resource and toolchain pins of §3.13 (EGC-D-12), with the cluster of the first apply destroyed before the next. This is the first apply of `infra/terraform/envs/local`: the directory held no state, and the previous cluster was built by hand. | `mise run tf:apply local` succeeds; `cilium status` reports `KubeProxyReplacement: True` and `Encryption: Wireguard`; V-8, V-22, V-23 and the `cilium status` half of V-6 pass; `encryption.bats` green. The `curl` half of V-6 needs the Gateway and closes with phase 2 |
| 2 | Edge: the manifests of §3.2 under `infra/k8s/gateway/`, with the backends of EGC-D-9, the access-log format and the `ReferenceGrant`; `infra/k8s/istio/` and `infra/k8s/opa/ext-authz-filter.yaml` deleted. OPA moves to `opa-system` (EGC-D-10): its Application's destination and `infra/k8s/network-policy/opa-system.yaml`. The AppProject whitelists as approved in phase 0a: the Istio kinds and the `istio-system` destination leave, `SecurityPolicy`, `ClientTrafficPolicy`, `EnvoyProxy` and `ReferenceGrant` join the namespace list, `opa-system` joins the destinations, and `GatewayClass` joins the cluster list. The edge path's network rules of §3.3, without which no request reaches the application over the ingress: `allow-ingress-gateway-from-world`, `allow-egress-gateway` in `envoy-gateway.yaml`, `allow-ingress-frontend-from-gateway`, `allow-ingress-register-from-gateway` and `allow-ingress-keycloak-from-gateway`. The ArgoCD objects of §3.7. `edge-routing.bats` per §3.9. The watch-list check of §3.8 (EGC-D-17) and the k3d network removal of §3.5 (EGC-D-18). The static route of §3.2 (EGC-D-20). Kyverno removed per EGC-D-7: its Application, its AppProject, the ClusterPolicy, `kyvernopolicy.rego` and its line in `run-regression.sh`. The conftest policies of §3.8 replace `envoyfilter.rego`, `peerauthentication.rego`, `requestauthentication.rego` and `authorizationpolicy.rego`, `ciliumnetworkpolicy.rego` recognises the new front door, and `run-regression.sh` runs them. `header-security.bats`, `opa-authz.bats`, `admin-path-deny.bats`, `pod-security.bats` and the helper change per §3.9. | V-1, V-2, V-3, V-5, V-6, V-9, V-10 to V-15 and V-17 to V-20, V-24 and V-25 pass; EGC-D-5 is ruled; those five suites and `mise run test:static` green |
| 3 | East-west: the removals of §3.3 in `register.yaml`, `infra.yaml` and `argocd.yaml`, and `allow-ingress-intra-namespace`. `network-isolation.bats` and `health-probes.bats` change per §3.9. `ciliumnetworkpolicy.rego` loses its rules on the probe address. The files of §3.10. | V-4, V-7 and V-16 pass; those two suites and `mise run test:static` green |
| 4 | OPA, SpiceDB and PostgreSQL: `allow.rego` changed only if EGC-D-5 requires it; EGC-D-4 implemented; workspace records in PostgreSQL per §3.12 (EGC-D-8), with the two Secrets applied by hand before the sync. | `tests/opa/allow_test.rego` green; `spicedb*.bats` green; V-21 passes |
| 5 | The whole suite in strict mode. `tests/run-regression.sh` without its Istio steps. Every row of `EGC-TEST-DISPOSITION.md` is checked against the suites as they now stand. | `mise run test` green in strict mode |
| 6 | Documentation: the tutorial set rewritten to the `doc-writing-style` rules from `EGC-BRINGUP-LOG.md`, whose every entry reaches a tutorial step; the glossary rows of `GITOPS-OPERATIONS.md` replaced; `SECURITY-FLOW.md`, `THREAT-CATALOG.md`, `TESTING.md` and `START-HERE.md` rewritten; the Istio-era documents moved to `docs/archive/`. The last step of the tutorial set is `mise run test` in strict mode. | one run from an empty machine: the cluster torn down, `START-HERE.md` and the tutorials it names followed word for word, reaching the end state of §1 on k3d with no reference to Istio, and their last step, `mise run test` in strict mode, green |

## 5. Decision-record alignment

| Record | Effect |
|---|---|
| ADR-INFRA-018 (new, this plan) | Edge enforcement by Envoy Gateway. East-west control by Cilium on application ports. Mutual TLS on each connection; WireGuard is not a security control on one node (amended 2026-11-18). The request path of §3.1. Amended 2026-11-17: §1 states the backends of EGC-D-9, OPA in `opa-system` and the access log without the path; §3 the watch list `[register, opa-system]`; §4 register's port admitted from the proxy pods only. |
| ADR-INFRA-004 | §1 three-layer table, §2 tunnel-port rule, §3 waypoint, §4 PeerAuthentication and the probe address: superseded by ADR-INFRA-018, each marked where it sits. §5 DNS egress stands. The appendix is archived. |
| ADR-INFRA-007 | Amended 2026-11-17 for EGC-D-9: §1 makes nginx the file server and admits register's port from the edge proxy pods only; §2 has the edge choose the backend, with the `Accept` rule on `/w/` and the duplicated path list checked by `edge-routing.bats`; §3's exception is the `register-public` route with both backends. §4 stands. |
| ADR-INFRA-002 | Amended 2026-11-17 for EGC-D-10: §4 moves OPA to `opa-system` with the `ReferenceGrant` and states the reason. Its appendix, which argued for deferring the move, moves to `docs/archive/`. §1 to §3 stand. |
| ADR-INFRA-009 | §1's chain moves from the waypoint to Envoy Gateway's `SecurityPolicy`. §2 and §3 stand. |
| ADR-INFRA-013 | §1 "k3s kube-proxy is kept" and the rejected alternative of kube-proxy replacement are superseded by EGC-D-2. §3's rule selects the proxy pods of EGC-D-1, and its port becomes the proxy's container port 10443, which serves the listener on 443 (§3.3, check V-17). §2 stands. |
| ADR-INFRA-015 | Per EGC-D-4: §1 stands, §2 and §3 are retired, and a new section records the accepted residual. That section, §6, also records the SpiceDB proxy of PLAN-TLS §4.6, ruled on 2026-11-16, and the narrower residual it leaves. |
| ADR-INFRA-012 | §4 states how a new adoption's period is counted, ruled 2026-11-15. Amended 2026-11-17 for EGC-D-12: no period is longer than 30 days, the T1 new-adoption and major-update periods fall from 90 days to 30, and a minor or major update counts from the first release of the line moved to. The pins of §3.13 meet it. The §7 registry carries the versions of §3.13 with their cooldown records, gains a row for `envoyproxy/gateway-helm` and loses the Istio row and the `kyverno/kyverno` row (EGC-D-7). Its toolchain row loses `istioctl`. Its implementation table loses the `kyverno.yaml` row. |
| ADR-INFRA-016 | The rule stands. The scope sentence of §1 and the platform-chart table of §2 name Envoy Gateway in place of Istio. The `kyverno/kyverno` exception row of §2 and the `kyverno.yaml` implementation row leave (EGC-D-7). |
| ADR-INFRA-017 | The rule stands. The tool list in its context loses `istioctl`. |
| ADR-INFRA-001, 002, 005, 010 | The rules stand. Each has passages that name an Istio resource, the tunnel, or the `mesh-policy` Application, and those passages are reworded: the file path in 001's implementation table, the example policy in 002, the example manifests in 005, the port note in 010. |
| ADR-INFRA-008 | Retired by EGC-D-7: its obsolescence criterion is met, so the record moves to `docs/archive/ADR-INFRA-008.md`. |
| ADR-INFRA-003 | The rule stands. Per EGC-D-7, the admission-control concern and the `kyverno` row leave the project table, `kyverno` leaves the `platform` row's destinations and `ClusterPolicy` its kinds, and the `kyverno.yaml` row leaves the implementation table. Per EGC-D-10 the `platform` row gains `opa-system`, and per EGC-D-8 the `infra` row gains `register-db`. |
| ADR-INFRA-014 | The rule stands. Its paths and Application name are reworded for the edge, and `kyverno/...` leaves the list of shared files (EGC-D-7). |
| ADR-INFRA-006 | Compliant. Its reference to ADR-INFRA-004 §1 is repointed to ADR-INFRA-018 §4. For EGC-D-8 each namespace holds its own Secret for register's database role, and the superuser's stays in `infra`. |
| ADR-INFRA-011 | Compliant, no change. |
| register ADR-012, in the sibling repository `register` | §1 names Istio ambient and §7 names the waypoint. The amendment is register's work, recorded once by phase 0a. |

Passages the plan contradicts, each resolved by the amendment above. ADR-INFRA-004 §3: "A waypoint proxy must be deployed in the register namespace in every environment". ADR-INFRA-013, alternatives: "Keep kube-proxy; do not enable kpr". ADR-INFRA-015 §2: "evaluated against the caller's mTLS-verified SPIFFE identity, never the bearer token". `docs/THREAT-CATALOG.md`: "All namespaces with `istio.io/dataplane-mode: ambient` MUST have the Istio ambient mesh active". ADR-INFRA-007 §1: "All Accept-header routing lives in nginx config, not in Gateway API resources", and §2: "Every route has the same backend, and no route matches a header" (EGC-D-9). ADR-INFRA-002 §4: "OPA should be moved to a dedicated `opa-system` namespace in a future iteration" (EGC-D-10).

The `infra-adr-constraints` skill was updated on 2026-11-17 for these amendments: OPA's namespace in the boundary table, the invariants and the negative constraints, the backends and register's port, the access log, the SpiceDB proxy, the retirement of ADR-INFRA-008, and the interaction rows `002 × 018`, `015 × the application` and `007 × the application`.

The `infra-adr-constraints` skill restates rules from ADR-INFRA-004, 007, 009, 013 and 015 that this plan retires. Its boundary table, its positive invariants, its negative constraints and its interaction rows `005 × 004` and `007 × 004 × 012` are rewritten in phase 0a.

## 6. Decisions

**EGC-D-1 — ruled: the proxy pods run in the `register` namespace.** Gateway Namespace Mode with the watched-namespace list `[register]`, which EGC-D-10 extends with `opa-system`. The ruling is conditional on check V-5. If the proxy pod violates the `restricted` Pod Security level, the fallback is applied in phase 2 without a new ruling: the deploy type returns to the default and the policy files move to `envoy-gateway-system`.

**EGC-D-2 — ruled: Cilium replaces kube-proxy in this plan.** kube-proxy replacement and eBPF masquerade are on, and k3s starts without kube-proxy in both environments. The reason: a datapath changed after the edge is verified could change the edge's behaviour.

**EGC-D-3 — ruled: WireGuard between nodes, and TLS on each connection.** This plan installs WireGuard. PLAN-TLS installs the per-connection TLS. The reason for both layers: WireGuard exists only while Cilium is the network layer, and a later change of runtime would remove it with no error. TLS checked by the endpoints does not depend on the network layer, and an endpoint that stops offering it makes the connection fail. On 2026-11-14 the user widened the second layer from server certificates to mutual TLS wherever the software supports it. That scope is TLS-D-1 in PLAN-TLS. On 2026-11-18 the user ruled that WireGuard is not a security property: the cluster has one node, so no traffic crosses between nodes and WireGuard encrypts nothing. Mutual TLS is the only layer. The WireGuard setting stays on, and no record lists it as a control.

**EGC-D-4 — ruled: SpiceDB keys stay separate per caller, and the write gate is retired.** ADR-INFRA-015 §1 stands. Its gate on `WriteRelationships`, keyed on the caller's mesh identity, has no identity to key on once the mesh is gone. Cilium admits SpiceDB only from the register pod and the runner. The accepted residual: a compromised register server may write any relation type. Within one tenant that adds little, because an owner grant already confers every permission. "One SpiceDB per tenant" stays the recorded boundary for tenants. It needs a tenant concept in register's model, and no plan in either repository holds it today. The proxy of PLAN-TLS §4.6, ruled on 2026-11-16, later limits register to its two SpiceDB calls.

**EGC-D-7 — ruled 2026-11-16: the proxy pod's seccomp profile is set in the `EnvoyProxy`, and Kyverno is removed.** ADR-INFRA-008 installed Kyverno only to add `seccompProfile: RuntimeDefault` to pods a controller generates in `register`. Its obsolescence criterion is "when every controller-generated pod in `register` — the Envoy Gateway proxy — carries `seccompProfile: RuntimeDefault` without the mutation". Envoy Gateway sets that profile on both proxy containers by default, read at v1.8.6 for this ruling and again at v1.9.3 (§3.6), and the `EnvoyProxy` of §3.2 sets it on the pod. No other controller generates pods in `register`. A pod created there without the profile is refused by the `restricted` Pod Security level, and the Deployment's events name the field. Removing Kyverno removes an upstream chart with 22 CRDs, its webhooks and its cluster-wide roles.

**EGC-D-8 — ruled 2026-11-17: the cluster stores workspace records in PostgreSQL.** Persistence in the cluster means both stores: Irmin for the trees and PostgreSQL for the workspace record. §3.12 writes the change out.

**EGC-D-9 — ruled 2026-11-16: the edge routes API calls straight to the register server.** `/w/` with `text/html` in `Accept`, and every path that is not an API path, go to the frontend. `/w/` otherwise, `/workspaces`, `/distribution`, `/health` and `/docs` go to register on 8090. Cilium admits register's 8090 from the edge proxy pods only, and the frontend's rule to reach register is removed. The reason: register trusts the identity headers it receives, and only the edge proxy validates the token behind them. With the frontend relaying API calls, whoever controls the nginx pod could present any identity to register. The cost: the list of API paths exists in the frontend image and in the routes. `edge-routing.bats` 1.1 and 1.2 fail when they differ. The frontend image runs unchanged, and its proxy rules keep serving Docker Compose. ADR-INFRA-007 was amended for this ruling on 2026-11-17.

**EGC-D-10 — ruled 2026-11-16: OPA runs in its own namespace, `opa-system`, reached through a `ReferenceGrant`.** The reason: the `app` AppProject and the `deployer` Role may write Deployments and ConfigMaps in `register`, which is what OPA and its policy are, and neither reaches `opa-system`. The wiring is the standard Gateway API one: the SecurityPolicies name the Service `opa` in `opa-system`, a `ReferenceGrant` there permits it, and `opa-system` joins the controller's watch list. A watched namespace gives the controller a Role that may write Services, ConfigMaps and Deployments there. That adds no power over the authorization decision, because the controller already writes the proxy's configuration, which decides whether OPA is called at all. The network path does not change: every pod is on one node, and Cilium admits OPA's 9191 from the proxy pods only, in either namespace. ADR-INFRA-002 §4 was amended for this ruling on 2026-11-17.

**EGC-D-11 — ruled 2026-11-17: the bring-up is recorded as it runs, and the tutorial run ends with the suite.** Phases 1 to 5 write their manual bring-up steps into `EGC-BRINGUP-LOG.md` as they run them, and phase 6 writes the tutorial set from that record. The reason for the record: Terraform and ArgoCD hold most of the bring-up, and the steps they do not hold are the ones lost when the tutorial is written from memory after the phases, recovery steps above all. The reason for ending the tutorial run with `mise run test`: following a tutorial shows its commands work, while the suite shows the platform has the properties this plan states. Leaving out `allow-ingress-register-from-gateway`, for example, leaves every pod Ready and the frontend loading, and only `edge-routing.bats` and `network-isolation.bats` see the API calls dropped. The validation of the Istio-era `docs/tutorial-paths/gitops-rollout.md`, paused at its Section 4, is not resumed, because phase 0b removes the cluster it describes and phase 6 replaces it.

**EGC-D-12 — ruled 2026-11-17: every platform component moves to the newest version its cooldown allows, and no cooldown is longer than one month.** The user ruled after the first apply failed: Envoy Gateway v1.8.6's Gateway API CRDs need a newer Kubernetes than k3s v1.30.0, and line 1.8 reached end of life on 2026-11-08. ADR-INFRA-012 §4 was amended the same day: the T1 new-adoption and major-update periods fall from 90 to 30 days, and an update counts from the first release of the line moved to. §3.13 lists the versions, the forced changes and the explicit reviews of the three major updates.

**EGC-D-13 — ruled 2026-11-17: pods use Cilium's per-packet Service translation (`socketLB.hostNamespaceOnly=true`).** The second apply's pods could not reach the API server through `10.43.0.1:443`. From the CoreDNS pod's network namespace a connection to `10.43.0.1:443` timed out, while `172.19.0.3:6443`, the node's address, answered. Cilium's service table held the right backend, and its status read `Socket LB Coverage: Full`, so pod traffic depended on connect-time translation, which did not take effect in the k3d node. Cilium's kube-proxy-free guide at `v1.20.4` documents `socketLB.hostNamespaceOnly=true` for pods where "the socket-level loadbalancer is ineffective (e.g., KubeVirt, Kata Containers, gVisor)": it "re-enables service lookup in the tc bpf program". Applied by hand to the cluster, it gave `Socket LB Coverage: Hostns-only`, `10.43.0.1:443` answered from the pod's network, and every kube-system pod became ready. Kube-proxy stays removed, so ADR-INFRA-013 §1 and ADR-INFRA-018 §5 hold. The alternatives were Cilium's own cgroup mount settings, whose premise the node's cgroup tree contradicted, and kube-proxy in the local cluster, which deviates from both records. The setting is in §3.3.

**EGC-D-14 — ruled 2026-11-17: every image the platform charts deploy is pinned by digest.** The security review found seven running images pinned by tag only: the Envoy Gateway controller, three cert-manager images, ArgoCD, the Image Updater, Dex and Redis. ADR-INFRA-012 §3 states "Container image | Digest (`sha256:...`). Tag is documentation only." A chart's version pin fixes the tag the chart writes and not the content behind it, so a tag moved in the vendor's registry would run new content at the next pod start. The alternative was an ADR-INFRA-012 amendment letting a chart's version govern its images, which accepts that path. The digests and the values that carry them are in §3.5 and §3.13. Each release's `precondition` refuses a chart version its digests were not read for.

**EGC-D-15 — ruled 2026-11-17: the root Application waits at each sync wave, and a test checks the namespace labels.** The platform module creates `register` and `opa-system` bare (§3.5), so an Application targeting them no longer fails while the namespaces chart has not labelled them. ArgoCD's `docs/operator-manual/health.md` at `v3.5.5` states: "The health assessment of `argoproj.io/Application` CRD has been removed in argocd 1.8 … You might need to restore it if you are using app-of-apps pattern and orchestrating synchronization using sync waves." The live `argocd-cm` held no such check, so waves 0 to 4 did not wait for each other, and a pod admitted before its namespace's label is never checked again by Pod Security. The ArgoCD release gains that page's health check (§3.13), and `pod-security.bats` gains tests 5.3 and 5.4 (§3.9). The cost the user accepted: a child Application that never becomes healthy halts every later wave. The alternative of Terraform writing the labels was not chosen, because it writes one value from two tools and leaves the other waves unordered.

**EGC-D-16 — ruled 2026-11-17: the namespace step follows the cluster and creates only a missing namespace.** As first written, `null_resource.watched_namespaces` ran again only when its namespace list changed. After `terraform apply -replace=null_resource.cluster` it did not run, and the Envoy Gateway release then failed with `namespaces "register" not found`. When the list changed, its `kubectl apply` of a bare Namespace deleted the labels ArgoCD had written, until self-heal restored them. The step now carries `cluster_id` in its triggers, and it creates a namespace only when `kubectl get` finds none (§3.5). The kubeconfig path reaches kubectl through the environment, which also removes the unquoted path the security review noted. The alternative, a recovery note in the bring-up log, left the label strip in place with no error. No destroy step is added. A full destroy removes the cluster or the VM, and a step deleting the namespaces would wait on the stale `metrics.k8s.io` API that the bring-up log records.

**EGC-D-17 — ruled 2026-11-18: a static check compares the watch list with the namespaces chart.** A namespace added to Envoy Gateway's watch list without an entry in `infra/helm/namespaces/values.yaml` is created bare and never labelled, and nothing fails. `tests/conftest/policy/combined/watchlist.rego` (§3.8) fails the static tier on that case, before anything is deployed. It lands in phase 2.

**EGC-D-18 — ruled 2026-11-18: the local environment's destroy removes the k3d network.** `terraform destroy` left the network `k3d-<cluster_name>`, and the next apply needed a manual `docker network rm`. `null_resource.k3d_network` (§3.5) removes it after the registry is deleted, so the tutorial run of phase 6 starts from a clean destroy. It lands in phase 2.

**EGC-D-19 — ruled 2026-11-18: the authenticated route's Allow rule matches the issuer claim.** The plan first wrote the rule's principal as `jwt: { provider: keycloak, scopes: [] }`. Envoy Gateway v1.9.3 refuses it: its CRD requires "at least one of claims or scopes", and `scopes` needs at least one item (server-side dry run, 2026-11-18). The principal matches the claim `iss` against the issuer the `keycloak` provider validates, so every validated token matches and `defaultAction: Deny` stays. Dropping the `authorization` block would also refuse a missing token, but it would leave the policy without the Deny that holds if the token is later made optional.

**EGC-D-20 — ruled 2026-11-18: a fourth route serves the SPA's own files without a token.** The three routes left `/`, `/assets/…` and `/config.json` on `register-authenticated`, so a browser without a token got 401 for the files it needs to start, in every authorization mode. Two options were weighed: a separate route `register-static` with no token check and no OPA call (A), or the same paths added to `register-public` (B). B would have sent every asset request through OPA, widened `allow.rego` and the public path set, and let an OPA outage blank the page. A was chosen. ADR-INFRA-007 §3, ADR-INFRA-018 §1, `infra-adr-constraints` and `infra-security-review` Pass S2 state the fourth route. §3.2 holds the manifest, §3.8 the two rule changes, §3.9 group 4 of `edge-routing.bats`.

**EGC-D-5 — open: the format of the roles header.**
The claim `realm_access.roles` is an array. `allow.rego` parses the header `x-user-roles` as a JSON array. Whether Envoy Gateway writes an array claim as a JSON array string is unverified, and check V-2 settles it. If it does, there is nothing to decide. If it does not, the options are to change `allow.rego` to the form Envoy Gateway writes, or to map the roles to a single-valued claim in the Keycloak realm (`infra/helm/keycloak/realms/*.json`). The options are weighed when the emitted form is known.

## 7. Verification

| Check | Command | Expected |
|---|---|---|
| V-1 forged header removed | `curl -sk https://localhost:8443/workspaces -H 'x-user-id: 00000000-0000-0000-0000-000000000001' -o /dev/null -w '%{http_code}'`, then the register access log | register logs no `x-user-id` (`header-security.bats`) |
| V-2 shape of the roles claim | a token with roles `[analyst]`; `kubectl -n opa-system logs deploy/opa` for `x-user-roles` | a JSON array string that `allow.rego` parses; otherwise EGC-D-5 |
| V-3 no token on a protected route | `curl -sk https://localhost:8443/api/anything -o /dev/null -w '%{http_code}'` | `401` |
| V-4 kubelet probes under default-deny | `kubectl -n register get pods` after the healthcheck CiliumNetworkPolicies are deleted | all Ready; if not, a `fromEntities: [host]` rule is added and §3.3 updated |
| V-5 proxy pod under `restricted` | `kubectl -n register get pods -l gateway.envoyproxy.io/owning-gateway-name=register-ingress`; `kubectl -n register get events --field-selector reason=FailedCreate` | pod Running, no PodSecurity event; otherwise the EGC-D-1 fallback |
| V-6 kube-proxy replacement with servicelb | `cilium status`; `kubectl -n kube-system wait --for=condition=Ready pod --all --timeout=120s`, whose pods each reach the API server through `10.43.0.1` (EGC-D-13); `curl -sk https://<node-ip>:443/health` from outside the cluster | `KubeProxyReplacement: True`; every pod `condition met`; `200` |
| V-7 port rule enforced inside the namespace | `bats tests/bats/network-isolation.bats -f '6\.'`: a pod with the register label calls the Irmin pod's IP on port 9999 | curl exit 28, a timeout. Exit 7, a refusal, means the packet reached the pod |
| V-8 WireGuard setting on, not a security control | `cilium encrypt status` | `Encryption: Wireguard` (`encryption.bats`) |
| V-9 trust store of the Envoy image | `kubectl -n register exec <proxy-pod> -- cat /etc/ssl/certs/ca-certificates.crt \| grep -c eMudhra` | `0`; otherwise the proxy image is overridden through an `EnvoyProxy` resource to the image the 1.9.3 notes name |
| V-10 identity headers removed before any filter | `curl -sk https://localhost:8443/health -H 'x-user-roles: ["team_admin"]'`, then `kubectl -n opa-system logs deploy/opa` for that request | the decision log's input carries no `x-user-roles` |
| V-11 OPA runs after the token filter | a token with roles `[analyst]` on a protected `GET`; the OPA decision log for that request | `200`, and the input carries `x-user-roles`. A `403` with no roles in the input means the filter order did not apply |
| V-12 one policy per route | `kubectl -n register get securitypolicy -o yaml`, the `status` of each | every policy `Accepted`, none `Conflicted` |
| V-13 identity on a public path | `bats tests/bats/header-security.bats -f '3\.[67]'`: `/workspaces` with a valid token, then with a tampered one; OPA's decision log for the first | the first's forwarded headers carry `x-user-id` equal to the token's `sub`; the second is `401`. The log entry also confirms the field path `input.attributes.request.http.headers` |
| V-14 the raw token stops at the proxy | `bats tests/bats/header-security.bats -f '3\.5'`: OPA's decision log for a request with a valid token | no `authorization` header among the forwarded headers; if one is there, it is presented before phase 2 closes |
| V-15 a body above 8192 bytes | a 16 KB `POST` with a valid token on a protected route | not `413`; if it is, it is presented before phase 2 closes |
| V-16 the proxy under default-deny | `kubectl -n register get gateway register-ingress -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}'`; `kubectl -n envoy-gateway-system get svc` | `True`; the configuration port listed is the 18000 of `allow-egress-gateway` |
| V-17 the proxy's HTTPS container port | `kubectl -n register get pods -l gateway.envoyproxy.io/owning-gateway-name=register-ingress -o jsonpath='{.items[0].spec.containers[?(@.name=="envoy")].ports[*].containerPort}'` | `10443` among the ports; otherwise the world rule of §3.3 and `ciliumnetworkpolicy.rego` name the port listed, and ADR-INFRA-018 records it |
| V-18 the served version of `ReferenceGrant` | `kubectl get crd referencegrants.gateway.networking.k8s.io -o jsonpath='{.spec.versions[?(@.served==true)].name}'` | `v1beta1` among the versions; otherwise `referencegrant.yaml` takes the version listed |
| V-19 no path in the edge's access log | `curl -sk https://localhost:8443/w/AAAAAAAAAAAAAAAAAAAAAA -o /dev/null`, then `kubectl -n register logs -l gateway.envoyproxy.io/owning-gateway-name=register-ingress -c envoy --since=1m \| grep -c AAAAAAAAAAAAAAAAAAAAAA` | `0`, and the last line carries `route_name` |
| V-20 the API path lists agree | `bats tests/bats/edge-routing.bats -f '1\.'` | both pass; a path either test names is added to the routes or to the frontend image |
| V-22 every platform image is pulled by digest (EGC-D-14) | `kubectl get pods -A -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' \| grep -v '@sha256:' \| grep -v -e '^rancher/' -e 'coredns' -e 'local-path' -e 'metrics-server' -e 'klipper'` | no line: every Envoy Gateway, cert-manager, ArgoCD, Dex, Redis and Image Updater container names a digest. The excluded images belong to k3s itself |
| V-23 the root Application holds a wave until it is Healthy (EGC-D-15) | `kubectl -n argocd get cm argocd-cm -o jsonpath='{.data.resource\.customizations\.health\.argoproj\.io_Application}' \| head -1` | `hs = {}` |
| V-24 destroy leaves no k3d network (EGC-D-18) | `terraform -chdir=infra/terraform/envs/local destroy`; `docker network ls --filter name=k3d-register-dev -q` | the destroy succeeds; the second command prints nothing |
| V-25 the watch-list check fails on an unlabelled namespace (EGC-D-17) | the `run-regression.sh` command of §3.8 on today's files; the same command on a copy of `main.tf` in a scratch directory with `"billing"` added to `watched_namespaces` | exit `0`; exit `1` with the line `namespace 'billing' is in Envoy Gateway's watch list and has no entry in infra/helm/namespaces/values.yaml` |
| V-21 a workspace survives a register restart | create a workspace over the ingress and note its key; `kubectl -n register rollout restart deploy/register`; when it is Ready, `GET /w/<key>/risk-trees` with `X-Branch: main` | `200`, the tree created before the restart listed |
| Suite | `mise run test` | exit code 0, strict mode |

## 8. File inventory

The file inventory is `docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER-INVENTORY.md`. Only the user writes it, through `.claude/bin/approve-inventory`.

Three entries need a note the inventory cannot carry. `infra/argocd/apps/mesh-policy.yaml` is renamed to `edge-policy.yaml`. `infra/helm/opa/policies/allow.rego` changes only if EGC-D-5 requires it. `docs/adr/ADR-INFRA-004-appendix.md` and `docs/adr/ADR-INFRA-008.md` move to `docs/archive/`. `infra/argocd/apps/kyverno.yaml`, `infra/argocd/projects/kyverno.yaml`, `infra/k8s/kyverno/inject-seccomp-profile.yaml` and `tests/conftest/policy/kyvernopolicy.rego` are deleted. `docs/adr/ADR-INFRA-002-appendix.md` moves to `docs/archive/`. The two files under `infra/secrets/` are written in plaintext, encrypted with `sops --encrypt` by the user and committed only in encrypted form. The six skills under `.claude/skills/` change in phase 0a and are not listed, because they are outside the gated region.


Sibling repository `register`, named once: `docs/dev/decision-records/ADR-012.md` §1 and §7 are amended there, and `docs/dev/TODO.md` receives the task in phase 0a.

## 9. Terminology impact

The glossary rows "Ambient mode", "ztunnel" and "Waypoint proxy" in `docs/GITOPS-OPERATIONS.md` are retired. "Envoy" is reworded to name Envoy Gateway as its control plane. Rows "Envoy Gateway" and "SecurityPolicy" are added. "Admission controller" was stale under EGC-D-7, and its last sentence became "Pod Security admission is the one in use." on 2026-11-17. A row "ReferenceGrant" is added in phase 6: a Gateway API object in a namespace that permits objects in another namespace to name its Services. Register's `docs/user/TERMINOLOGY.md` defines no infrastructure term and is unaffected.

## 10. Sources outside the repositories

- Envoy Gateway API reference, the `ExtAuth` type with `bodyToExtAuth`: https://gateway.envoyproxy.io/docs/api/extension_types/
- Envoy Gateway JWT authentication and claim-to-header: https://gateway.envoyproxy.io/docs/tasks/security/jwt-authentication/
- Envoy Gateway JWT claim authorization: https://gateway.envoyproxy.io/docs/tasks/security/jwt-claim-authorization
- Envoy Gateway external authorization: https://gateway.envoyproxy.io/docs/tasks/security/ext-auth
- The array-claim issue behind EGC-D-5: https://github.com/envoyproxy/gateway/issues/3084
- Gateway Namespace Mode: https://gateway.envoyproxy.io/docs/tasks/operations/gateway-namespace-mode/
- Envoy Gateway release notes used for the version table: https://gateway.envoyproxy.io/news/releases/notes/v1.8.0/ , https://gateway.envoyproxy.io/news/releases/notes/v1.8.6/ , https://gateway.envoyproxy.io/news/releases/notes/v1.9.0/ , https://gateway.envoyproxy.io/news/releases/notes/v1.9.3/
- Envoy Gateway security policy: https://github.com/envoyproxy/gateway/blob/main/SECURITY.md
