# EGC test disposition

**Plan:** `docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md`, phase 0a.
**Written:** 2026-11-15.
**Approval:** decision trigger 8 of the `infra-working-protocol` skill (removing, weakening or reframing a conftest `deny` rule or a BATS assertion). Approved on 2026-11-17. Phase 5 checks every row against the suites as they then stand.

This document has one row for each rule in the conftest policies that PLAN-EGC deletes or rewrites, and one row for each test in the BATS suites it deletes or rewrites. Each row is marked with one of three outcomes:

- **kept**: the rule or test stays, unchanged or with only its address, helper or comments changed;
- **moved**: the property it checked is checked by the named new rule or test;
- **retired**: no successor checks it, and the reason is given.

A rule or test that is moved checks the same property against a different resource. The successor's code is written out in the plan: conftest in §3.8, BATS in §3.9. Suites the plan leaves unchanged apart from added tests and addresses have no rows here: `pod-security.bats`, which gains group 6, tests 6.1 to 6.4, and whose test 3.1 looks for OPA in `opa-system`; `edge-routing.bats`, which is new; and `spicedb.bats`, whose comments change.

Three rows are retired subject to a check. If check V-4 fails, the kubelet probes need a rule after all, and the plan restores a rule and its tests, naming `host` as the source where today's name `169.254.7.127/32`.

## 1. Conftest policies

### `tests/conftest/policy/envoyfilter.rego` (deleted)

| Rule | Outcome | Successor or reason |
|---|---|---|
| An EnvoyFilter that removes headers must remove all of `x-user-id`, `x-user-email`, `x-user-roles` | moved | `gateway.rego`: a `ClientTrafficPolicy` must remove all three in `earlyRequestHeaders` |
| `strip-identity-headers` must select the waypoint (`gateway.istio.io/managed`) | moved | `combined/edge.rego`: every Gateway has a `ClientTrafficPolicy` that targets it and removes all three |

### `tests/conftest/policy/requestauthentication.rego` (deleted)

| Rule | Outcome | Successor or reason |
|---|---|---|
| `outputClaimToHeaders` maps claim `sub` to header `x-user-id` | moved | `securitypolicy.rego`: every jwt provider maps `sub` to `x-user-id` in `claimToHeaders` |
| A jwtRule has an `audiences` field | moved | `securitypolicy.rego`: a provider with no audiences fails. One rule covers an absent field and an empty list |
| A jwtRule's `audiences` list is not empty | moved | the same `securitypolicy.rego` rule as the row above |

### `tests/conftest/policy/authorizationpolicy.rego` (deleted)

| Rule | Outcome | Successor or reason |
|---|---|---|
| No DENY AuthorizationPolicy names an identity header (C1 guard) | moved | `securitypolicy.rego`: no `Deny` authorization rule names an identity header |
| An ALLOW policy has a rule with `requestPrincipals`, or every rule is path-only (the public-path exception) | moved | `securitypolicy.rego`: every `Allow` rule names a `jwt` principal, and `authorization` sets `defaultAction: Deny`. The public-path exception becomes a route: `httproute.rego` pins `register-public` to its three matches |
| A DENY policy is attached to the waypoint Gateway, not to pods by selector | moved | `securitypolicy.rego`: a `SecurityPolicy` names exactly one target, and that target is an `HTTPRoute` |
| A DENY rule with none of `to`, `from`, `when` (matches every request in the namespace) | retired | A rule with no conditions denied every request to the waypoint, which served the whole namespace. A `SecurityPolicy` is scoped to one route by its target. `register-admin-deny` is meant to have no rules and deny everything on its route, which `admin-path-deny.bats` 1.1 asserts. On `register-authenticated`, a dropped `Allow` rule gives 403 on every authenticated request, and `header-security.bats` 3.1 and `opa-authz.bats` 3.1 fail on it |

### `tests/conftest/policy/peerauthentication.rego` (deleted)

| Rule | Outcome | Successor or reason |
|---|---|---|
| A namespace-level PeerAuthentication is STRICT | retired | No PeerAuthentication exists. Mutual TLS on each connection is asserted live by PLAN-TLS check T-8 in `encryption.bats` |
| No port-level override uses DISABLE | retired | Same reason: no PeerAuthentication exists |
| PERMISSIVE only on the known probe ports | retired | Same reason. The probe workaround it guarded is gone with ztunnel |

### `tests/conftest/policy/ciliumnetworkpolicy.rego` (rewritten in phase 3)

| Rule | Outcome | Successor or reason |
|---|---|---|
| A health-check policy admits only `169.254.7.127/32` | retired, subject to V-4 | The source address was ztunnel's rewritten probe source. Without ztunnel, probes arrive from the node |
| A namespace-wide health-check policy lists no ports | retired, subject to V-4 | Same: the policies it checks are deleted |
| A namespace-wide health-check policy sets `enableDefaultDeny` false both ways | retired, subject to V-4 | Same |
| Only the front door admits `world`: canonical name, `gateway-name` selector, port 443 | kept | Rewritten in place: the selector becomes `gateway.envoyproxy.io/owning-gateway-name: register-ingress` and the port becomes 10443, the container port Cilium sees |

### `tests/conftest/policy/kyvernopolicy.rego` (deleted in phase 2, EGC-D-7)

| Rule | Outcome | Successor or reason |
|---|---|---|
| A ClusterPolicy sets `failurePolicy: Ignore` | retired | No ClusterPolicy exists. The rule kept a Kyverno outage from blocking pod creation, and Kyverno is removed |
| `inject-seccomp-profile` injects `RuntimeDefault` | moved | `pod-security.bats` 6.3: the proxy pod declares `RuntimeDefault` itself, through the `EnvoyProxy`. 6.2 fails on any pod Pod Security refused |
| `inject-seccomp-profile` is scoped to the `register` namespace | retired | The policy it scoped is deleted. The `restricted` level on `register`, whose labels the namespaces chart sets, is what requires the profile |

## 2. BATS suites

### `tests/bats/header-security.bats` (rewritten in phase 2)

| Test | Outcome | Successor or reason |
|---|---|---|
| 1.1 HCM `request_headers_to_remove` includes identity headers | moved | 1.2 the `ClientTrafficPolicy` is accepted; 5.3 it removes all three |
| 1.2 `jwt_authn` filter present in the waypoint | moved | 1.3 every SecurityPolicy accepted, none conflicted. The proxy image has no shell from which to read its configuration dump |
| 1.3 `rbac` filter present in the waypoint | moved | 1.3, as above |
| 1.4 `ext_authz` filter present in the waypoint | moved | 1.3, and 5.5 both OPA-calling policies fail closed |
| 1.5 the three filters coexist in the chain | moved | 1.4 the Gateway takes its filter order from `register-proxy`; `opa-authz.bats` 3.3 shows OPA receiving the roles header (V-11) |
| 2.1 `/health` returns 200 without a token | kept | |
| 2.2 authenticated route rejects a request without a token | kept | |
| 2.3 forged `x-user-id` without a token grants nothing | kept | |
| 2.4 forged `x-user-id` on a public route is stripped, not denied (C1) | kept | |
| 3.1 valid token accepted on an authenticated route | kept | |
| 3.2 valid token + forged `x-user-id` passes (C1) | kept | |
| 3.3 tampered token rejected | kept | |
| 3.4 app receives `x-user-id` equal to the token's `sub` (`/debug/headers`) | kept | Rewritten to read OPA's decision log. The application has no `/debug/headers` endpoint, so the old test always skipped. New 3.5, 3.6 and 3.7 join it |
| 4.1 direct pod access blocked by NetworkPolicy | kept | |
| 4.2 PeerAuthentication STRICT active in `register` | moved | PLAN-TLS check T-8 in `encryption.bats`: mutual TLS on each connection. No connection is encrypted until PLAN-TLS lands (plan §3.4) |
| 5.1 RequestAuthentication `keycloak-jwt` names the issuer | moved | 5.1 the authenticated route's provider names the issuer |
| 5.2 `outputClaimToHeaders` maps `sub` to `x-user-id` | moved | 5.2 both providers map `sub` to `x-user-id` |
| 5.3 AuthorizationPolicy `require-jwt` exists with ALLOW | moved | 1.3 `register-authenticated` accepted; `securitypolicy.rego` requires its Allow rule to name a jwt principal |
| 5.4 no DENY AuthorizationPolicy names an identity header (C1) | moved | 5.4 no `Deny` authorization rule names an identity header |
| 5.5 EnvoyFilter `strip-identity-headers` exists | moved | 5.3 the `ClientTrafficPolicy` removes all three headers |
| 5.6 EnvoyFilter `opa-ext-authz` exists | moved | 5.5 both OPA-calling policies set `failOpen: false` |

### `tests/bats/opa-authz.bats` (rewritten in phase 2)

| Test | Outcome | Successor or reason |
|---|---|---|
| 1.1 OPA pod running | kept | Looks in `opa-system` (EGC-D-10), and its name says so |
| 1.2 OPA health check on 8282 | kept | Looks in `opa-system` |
| 1.3 ext_authz EnvoyFilter uses `failure_mode_deny: true` | moved | 1.3 the OPA call is fail-closed (`failOpen: false` on `register-authenticated`) |
| 1.4 ext_authz timeout ≤ 200 ms | moved | 1.4 the `extAuth.timeout` ≤ 200 ms, parsed as a Gateway API duration |
| 2.1 `/health` returns 200 without a token | kept | |
| 3.1 recognised role reaches protected routes | kept | New 3.3 joins group 3 (V-11) |
| 3.2 authenticated GET on a standard path | kept | |
| 4.1 no token on a protected route gives 401 or 403 | kept | |
| 4.2 expired token rejected | kept | |
| 5.1–5.4 viewer write protection and read access | kept | |
| 6.1–6.2 admin cache gate | kept | |
| 7.1–7.4 OPA ConfigMap and policy content | kept | Read from `opa-system` |
| 8.1–8.2 ROPC rejected | kept | |

### `tests/bats/admin-path-deny.bats` (rewritten in phase 2)

| Test | Outcome | Successor or reason |
|---|---|---|
| 1.1 `deny-admin-paths` exists with action DENY | moved | 1.1 `register-admin-deny` denies by default and has no rules |
| 1.2 attached to the waypoint, not to pods by selector | moved | 1.2 it names `HTTPRoute/register-admin` and nothing else |
| 1.3 covers the `/admin` prefix and the bare `/admin` | moved | 1.3 `register-admin` matches `Exact:/admin` and `PathPrefix:/admin/` |
| 1.4 the waypoint's RBAC configuration names the policy | moved | 1.4 Envoy Gateway accepted `register-admin-deny` |
| 1.5 the waypoint's RBAC configuration carries the `/admin` matcher | moved | 1.3, and `httproute.rego` statically |
| 2.1 the in-cluster probe reaches the application through the waypoint | retired | A pod in the cluster passes no proxy once the waypoint is gone, and Cilium admits the register pod only from the edge proxy pods. `network-isolation.bats` 6.3 asserts that a register-labelled pod cannot call register. The edge is tested over the ingress |
| 2.2 the probe's token is accepted on a protected path (control) | moved | 2.1 the same control, over the ingress |
| 2.3 an authenticated `/admin` request is refused | moved | 2.2, over the ingress |
| 2.4 the refusal comes from Envoy's RBAC filter | moved | 2.3 the body is `RBAC: access denied` |
| 2.5 an unauthenticated `/admin` request is refused | moved | 2.4, over the ingress |
| 3.1 `/admin` over the ingress refused, not the SPA shell | kept | Comment reworded |
| 3.2 the SPA shell still served for navigation | kept | |
| 3.3 public capability and health routes still answer | kept | |

### `tests/bats/network-isolation.bats` (rewritten in phases 2 and 3)

| Test | Outcome | Successor or reason |
|---|---|---|
| 1.1–1.4 default-deny-all in `register` and `infra`, both directions | kept | |
| 2.1 HBONE intra-namespace policy in `register` | retired | The tunnel is gone. 2.6 asserts that no rule admits port 15008 |
| 2.2 HBONE intra-namespace policy in `infra` | retired | Same |
| 2.3 HBONE from `register` to `infra` | retired | Same |
| 2.4 HBONE policies use port 15008 | retired | Same; 2.6 asserts the inverse |
| 3.1 waypoint ingress to register allowed | moved | 2.4 register admits the edge proxy on 8090 only |
| 3.2 waypoint egress to register allowed | moved | 2.1 the proxy's egress covers frontend, register, OPA, Keycloak, controller |
| 3.3 waypoint to OPA ingress allowed | moved | 2.3 OPA in `opa-system` admits the proxy on 9191 only |
| 3.4 waypoint to OPA egress allowed | moved | 2.1 |
| 3.5–3.8 register to PostgreSQL and Keycloak, DNS in both namespaces | kept | |
| 3.9 istiod to Keycloak key fetch | moved | 2.5 Keycloak admits the proxy for its signing keys |
| 3.10–3.12 register and SpiceDB rules | kept | |
| 4.1–4.3 health-check policies exist (OPA, register, Keycloak) | retired, subject to V-4 | Probes arrive from the node. `health-probes.bats` 1.2 fails if they stop arriving |
| 4.4–4.6 health-check sources restricted to `169.254.7.127` | retired, subject to V-4 | Same |
| 4.7–4.8 SpiceDB health-check policy and source | retired, subject to V-4 | Same |
| 5.1 direct pod access bypassing the waypoint blocked | kept | Comment reworded |
| 5.2 no policy allows arbitrary ingress to register pods | kept | |
| 5.3 waypoint egress to register uses 8090 | moved | 2.4 register admits the edge proxy on 8090 |
| 5.4 OPA ingress restricted to waypoint pods on 9191 | moved | 2.3 OPA admits only the proxy's label on 9191 |

Group 6 is new and has no predecessor. It enforces application ports inside a namespace, which the tunnel made unenforceable: 6.1, 6.2 (check V-7) and 6.3. Test 2.7, that the frontend has no egress rule to register, is new too (EGC-D-9).

### `tests/bats/health-probes.bats` (rewritten in phase 3)

| Test | Outcome | Successor or reason |
|---|---|---|
| 1.1 ASSURANCE-D1: every probed pod in an enrolled namespace has a probe rule | retired, subject to V-4 | No namespace is enrolled and the rule it checks, ASSURANCE-P1a, is deleted. 1.2 fails if probes stop arriving |
| 1.2 all pods in the project namespaces Running and Ready | kept | |
| 2.1–2.4 OPA, register, Keycloak, PostgreSQL health | kept | 2.1 looks for OPA in `opa-system` |
| 3.1–3.3 readiness probes on the dedicated ports | kept | 3.2 looks for OPA in `opa-system` |
| 4.1–4.3 no Service exposes a health or management port | kept | 4.1 reads OPA's Service in `opa-system` |

### `tests/bats/mtls-enforcement.bats` (deleted in phase 1; replaced by `encryption.bats`)

| Test | Outcome | Successor or reason |
|---|---|---|
| 1.1 PeerAuthentication STRICT in `register` | moved | PLAN-TLS check T-8 in `encryption.bats`: mutual TLS on each connection. No connection is encrypted until PLAN-TLS lands (plan §3.4) |
| 1.2 PeerAuthentication STRICT in `argocd` | moved | Same |
| 1.3 PeerAuthentication STRICT in `infra` | moved | Same |
| 1.4 no PeerAuthentication uses DISABLE | retired | No PeerAuthentication exists |
| 2.1 no PERMISSIVE override in any security namespace | retired | Same |
| 2.2 retired probe-exception PeerAuthentications stay retired | retired | Same |
| 3.1 ztunnel pods running in `istio-system` | retired | ztunnel is removed. `encryption.bats` 1.3 asserts no Istio namespace or CRD remains |
| 3.2 `register` enrolled in the ambient mesh | retired | `encryption.bats` 1.4 asserts no namespace carries the enrollment label |
| 3.3 `infra` enrolled in the ambient mesh | retired | Same |
| 3.4 all register pods captured by ztunnel | moved | PLAN-TLS check T-8 in `encryption.bats`, the encryption and caller identity the capture provided |
| 3.5 the ingress Envoy proxy connected to istiod | moved | `header-security.bats` 1.1 the Gateway is Programmed, which requires the proxy to hold its configuration |

## 3. What the outcomes add up to

Every security property the deleted rules and tests checked has a successor, with two exceptions.

- **Encryption between two pods on one node.** STRICT mTLS gave it, and nothing gives it between this plan and PLAN-TLS. The local k3d cluster is a single node, so every pod-to-pod connection there is plain. Plan §3.4 records this, and the constraint that no other environment is brought up in between.
- **The match-all DENY guard.** It is retired because its subject, one policy that served a whole namespace, no longer exists. The reasoning is in §1.
