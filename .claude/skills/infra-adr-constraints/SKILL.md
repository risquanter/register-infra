---
name: infra-adr-constraints
description: "Agent-efficient distillation of all accepted ADRs for the register-infra project. Load during any planning or implementation phase that introduces new Helm charts, ArgoCD apps, Gateway API or Envoy Gateway manifests, NetworkPolicies, or SOPS secrets. Use for: ADR compliance review, pre-implementation planning, architecture alignment checks, security boundary questions."
user-invocable: true
---

# ADR Constraints Reference — Register Infra

**This skill owns which design constraints bind.** It is the distillation of the
accepted ADRs in `docs/adr/`, so that upholding them does not require reading
all of them. It is lossy by design: it keeps each rule and drops its reasoning,
so it cannot carry an interaction between two rules. Before writing code or
manifests, check **When this skill is not enough** below — that section lists
what you must be touching to need the full ADRs, and **Known interactions**
records the traps that live between them.

## Boundary Ownership

| Concern | Owner | Never in |
|---|---|---|
| Policy source of truth | `infra/helm/<chart>/policies/*.rego` loaded via `Files.Get` | ConfigMap inline YAML |
| JWT validation | Envoy Gateway proxy (`SecurityPolicy` `jwt` + remote JWKS) | Application code |
| Identity header injection | `SecurityPolicy` `jwt.providers[].claimToHeaders` | Application code |
| Identity header stripping | `ClientTrafficPolicy` `earlyRequestHeaders.remove` on the Gateway (before routing) | `HTTPRoute` `RequestHeaderModifier`; a `SecurityPolicy` Deny rule |
| Path classes (SPA files / public / denied / token required) | One `HTTPRoute` per class, each with exactly one `SecurityPolicy` | A second `SecurityPolicy` on the same route |
| Backend choice (file server or API server), including the `Accept` split on `/w/` | `HTTPRoute` rules | The frontend's nginx config, in the cluster |
| Filter order (ext_authz after rbac) | `EnvoyProxy` `filterOrder`, referenced from the Gateway | Envoy Gateway's default order |
| Coarse authorization gate | OPA ext_authz (`allow.rego`), called from the `SecurityPolicy` `extAuth` | Application service layer |
| Pod-to-pod reachability | Cilium-enforced NetworkPolicy on the container port | A tunnel port rule |
| Pod-to-pod encryption and caller identity | Mutual TLS checked by both endpoints; one-way TLS plus the existing credential where the server cannot check a client certificate | Cilium WireGuard, which encrypts only between nodes and so nothing on one node |
| Fine-grained authorization | SpiceDB via app `AuthorizationService.check()` | OPA policy |
| SpiceDB tuple writes | `zed` CLI / K.6 provisioning job | Application runtime |
| Credential delivery | SOPS-encrypted Secret, per namespace | Plain Secret, env inline value |
| Namespace PSS labels + LimitRange | namespaces Helm chart (`infra/helm/namespaces/`) | `kubectl label` manual, ArgoCD `CreateNamespace=true` alone |
| Fail-closed component replicas | `replicaCount: ≥2` + PDB `minAvailable: 1` | Single-replica deployment |
| ArgoCD blast-radius scoping | Dedicated AppProject with explicit resource whitelists | `project: default` |
| OPA's Deployment and the ConfigMap holding its policy | `platform` AppProject, namespace `opa-system` | The `app` AppProject; the `register` namespace |
| Request path in the edge's access log | Nowhere: the `EnvoyProxy` access-log format omits it | Envoy Gateway's default format, which logs `x-envoy-origin-path` |

---

## Positive Invariants — Reach for These

| Pattern | Where | ADR |
|---|---|---|
| `Files.Get "policies/allow.rego"` in ConfigMap template | Any chart that mounts a policy file | ADR-INFRA-001 §1 |
| `register-infra/issuer-sync` annotation on raw manifests that cross-reference Helm values | Every `SecurityPolicy` with a `jwt` provider, and any new cross-file coupling | ADR-INFRA-001 §2 |
| `replicaCount: 2` + `PodDisruptionBudget minAvailable: 1` | Any component with `failOpen: false` or fail-closed semantics | ADR-INFRA-002 |
| One `SecurityPolicy` per `HTTPRoute`, holding `jwt`, `authorization` and `extAuth` together | Every route on `register-ingress` | ADR-INFRA-018 §1 |
| `ClientTrafficPolicy` removing `x-user-id`, `x-user-email`, `x-user-roles` | Every Gateway | ADR-INFRA-018 §2 |
| `EnvoyProxy` with `ext_authz` after `rbac`, referenced by `infrastructure.parametersRef` | Every Gateway | ADR-INFRA-018 §2 |
| Default-deny-all + one rule per flow on the destination's container port | Every namespace | ADR-INFRA-018 §4 |
| DNS egress rule (UDP+TCP port 53) | Every default-deny namespace | ADR-INFRA-004 §5 |
| SOPS-encrypted Secret per namespace | Every credential delivered to a pod | ADR-INFRA-006 |
| OPA reads `x-user-roles` header via `json.unmarshal` | `allow.rego` role extraction | ADR-INFRA-009 §2 |
| `deny` conditions integrated via `not denied` inside `allow` | `allow.rego` decision path | ADR-INFRA-009 §3 |
| `failOpen: false` with consequence comment referencing ADR-INFRA-002 | Every `SecurityPolicy` `extAuth` | ADR-INFRA-002 §3 |
| Four routes: `register-static` (`GET` of `/`, `/assets/` prefix, `/config.json` to `frontend:8080`; no token check, no OPA), `register-public` (`jwt.optional`), `register-admin` (`defaultAction: Deny`, `/admin` exact + `/admin/` prefix), `register-authenticated` (token required) | `register` edge policy | ADR-INFRA-007 §3, ADR-INFRA-018 §1 |
| API paths (`/w/` without `text/html` in `Accept`, `/workspaces`, `/distribution`, `/health`, `/docs`) routed to `register:8090`; `/w/` with `text/html` and every other path to `frontend:8080` | The rules of the three routes | ADR-INFRA-007 §2, §3 |
| Register's port 8090 admitted from the edge proxy pods only | `infra/k8s/network-policy/register.yaml` | ADR-INFRA-007 §1 |
| OPA in `opa-system`: its own default-deny, DNS egress, port 9191 admitted from the edge proxy pods; a `ReferenceGrant` there for the SecurityPolicies in `register`; `opa-system` in Envoy Gateway's watch list | `infra/k8s/network-policy/opa-system.yaml`, `infra/k8s/gateway/referencegrant.yaml`, the platform module's Envoy Gateway release | ADR-INFRA-002 §4, ADR-INFRA-018 §3 |
| HTTPS-only Gateway on :443, cert from a cert-manager ClusterIssuer | External ingress (`infra/k8s/gateway/gateway.yaml`) | ADR-INFRA-013 §2 |
| `world` ingress allow scoped to the proxy pods (`gateway.envoyproxy.io/owning-gateway-name: register-ingress`) on container port 10443 only | The single public front door under default-deny | ADR-INFRA-013 §3 |
| Cilium `kubeProxyReplacement: true`, k3s without kube-proxy | The platform module's Cilium release | ADR-INFRA-013 §1, ADR-INFRA-018 §5 |
| `destination.server: https://kubernetes.default.svc` | Every ArgoCD Application | ADR-INFRA-014 §1 |
| One SpiceDB preshared key per calling component, per-namespace secret | SpiceDB consumers (register app, runner) | ADR-INFRA-015 §1 |

---

## Negative Constraints

### Supply Chain Defence (ADR-INFRA-012)

**Blast radius tiers — classify before adopting anything:**

| Tier | What | Examples |
|---|---|---|
| T1 | Cluster-privileged | Charts installing CRDs/webhooks/ClusterRoles; Terraform providers; in-cluster CI runner actions |
| T2 | Cluster-scoped | Application container images; single-namespace Helm charts |
| T3 | CI build-time | GitHub Actions on hosted runners; linters; build tools |
| T4 | Dev environment | IDE extensions; local CLI plugins |

❌ NEVER source any artifact from a community fork, mirror, or third-party distribution at any tier.
✅ INSTEAD: primary vendor org only. If no official chart exists — write a local chart. Never substitute a community chart.

❌ NEVER use a mutable reference: `latest` tag, version range, or mutable GitHub Action tag.
✅ INSTEAD: container image digest (`sha256:...`), exact chart version, GitHub Action commit SHA.

❌ NEVER adopt a new T1/T2 artifact on its release date.
✅ INSTEAD: minimum cooldown from public release date before adoption:
- T1: 30 days new / 14 days patch / 30 days minor / 30 days major + explicit review
- T2: 30 days new / 7 days patch / 14 days minor / 30 days major
- T3: 14 days new / 3 days patch / 7 days minor / 14 days major
- T4: 7 days new / immediate patch
- A new adoption, a minor update and a major update each count from the first release of the line moved to; the pinned patch must also have passed the patch period from its own release. A Helm chart's lines are its chart minor versions.
- Exception only: CVE patch for a confirmed vulnerability in a deployed artifact — document CVE ID in commit.

❌ NEVER add a T1/T2 artifact without an approval record comment in the manifest:
```yaml
# Vendor: <org> — <URL>
# Security disclosure: <URL>
# Pinned: <exact version or digest>
# Cooldown elapsed: <release date> → adopted <date> (<N days>)
# Approved: ADR-INFRA-012. Reviewed: <date>
```

**Currently approved upstream Helm charts** (all others require a new entry in ADR-INFRA-012 §7):
| Chart | Vendor repo |
|---|---|
| `bitnami/postgresql` | `https://charts.bitnami.com/bitnami` |

---

### Helm Chart Sourcing (ADR-INFRA-016)

❌ NEVER deploy a workload from an upstream Helm chart by default.
✅ INSTEAD: local chart under `infra/helm/<workload>/`; the digest-pinned container image is the only external artifact.

An upstream chart is admissible only when all three ADR-INFRA-016 §2 conditions hold: official maintainer (the vendor org that publishes the image), resolvable `index.yaml` + exact `targetRevision` pin, and a rationale comment in the Application manifest.

---

### Configuration Single-Source-of-Truth (ADR-INFRA-001)

❌ NEVER embed a policy file inline in a ConfigMap.
✅ INSTEAD: `{{ .Files.Get "policies/allow.rego" | indent 4 }}` from canonical source in the chart.

❌ NEVER hardcode the same value (issuer URL, hostname, port) in both a Helm chart and a raw manifest without a cross-reference annotation.
✅ INSTEAD: annotate the raw manifest with `register-infra/issuer-sync: "<value>"` and document both locations.

---

### Fail-Closed Availability (ADR-INFRA-002)

❌ NEVER deploy a fail-closed component (`failOpen: false` or equivalent) with a single replica.
✅ INSTEAD: `replicaCount: 2` + PDB `minAvailable: 1`.

❌ NEVER set `failOpen: false` without a comment stating the consequence and referencing ADR-INFRA-002.
✅ INSTEAD:
```yaml
# failOpen: false means OPA unavailability → 403, not allow.
# This is the fail-closed posture required by the threat model.
# Consequence: OPA must have ≥2 replicas + PDB (ADR-INFRA-002).
failOpen: false
```

❌ NEVER deploy OPA into the application's namespace or from the `app` AppProject.
✅ INSTEAD: OPA's Application is in `platform` and deploys into `opa-system` (ADR-INFRA-002 §4).
*Rationale: the `app` project and the `deployer` Role may write Deployments and ConfigMaps in `register`, which is what OPA and its policy are.*

---

### AppProject Scoping (ADR-INFRA-003)

❌ NEVER use `project: default` for any Application except the root App of Apps.
✅ INSTEAD: assign each Application to its scoped project (`platform`, `infra`, `app`).

❌ NEVER use wildcards in `namespaceResourceWhitelist` or `clusterResourceWhitelist`.
✅ INSTEAD: enumerate exactly the kinds the chart creates. Audit with `helm template | grep "^kind:"`.

---

### Edge and East-West Controls (ADR-INFRA-018, ADR-INFRA-004 §5)

❌ NEVER attach two `SecurityPolicy` resources to one `HTTPRoute`.
✅ INSTEAD: one policy per route, carrying `jwt`, `authorization` and `extAuth` together.
*Rationale: the newer policy is marked `Conflicted` and has no effect; nothing fails.*

❌ NEVER remove identity headers with a route filter.
✅ INSTEAD: `ClientTrafficPolicy` `earlyRequestHeaders.remove` on the Gateway, which acts before routing.

❌ NEVER leave the Gateway on Envoy Gateway's default filter order.
✅ INSTEAD: an `EnvoyProxy` that places `envoy.filters.http.ext_authz` after `envoy.filters.http.rbac`, referenced from the Gateway's `infrastructure.parametersRef`.
*Rationale: the default order runs OPA before JWT validation, so OPA sees no `x-user-roles` and denies.*

❌ NEVER admit a pod-to-pod flow by namespace alone, or on a tunnel port.
✅ INSTEAD: one rule per flow, naming source pod, destination pod and the destination's container port. No mesh tunnel exists.

❌ NEVER send an API path to the frontend, or admit the frontend pod to the register server.
✅ INSTEAD: the route rule names `register:8090`, and Cilium admits that port from the edge proxy pods only (ADR-INFRA-007 §1, §2).
*Rationale: the register server trusts `x-user-id`, and only the edge proxy validates the token behind it.*

❌ NEVER create a default-deny namespace without a DNS egress rule.
✅ INSTEAD: include `allow-egress-dns` (UDP+TCP port 53) in every default-deny namespace (ADR-INFRA-004 §5).

❌ NEVER leave the edge proxy on Envoy Gateway's default access-log format.
✅ INSTEAD: an `EnvoyProxy` `telemetry.accessLog` format with no path field (ADR-INFRA-018 §1).
*Rationale: the default format logs `x-envoy-origin-path`, and a capability URL's path is the workspace key.*

---

### Secrets (ADR-INFRA-006)

❌ NEVER commit a plaintext Secret manifest.
✅ INSTEAD: `sops --encrypt` before committing; only `.enc.yaml` files in `infra/secrets/`.

❌ NEVER share a Secret across namespaces via a cross-namespace reference or Reflector.
✅ INSTEAD: per-namespace SOPS-encrypted Secret with a dedicated credential (not shared superuser).

❌ NEVER add DB_* env vars for a service that uses in-memory storage.
✅ INSTEAD: defer DB_* wiring until the backing store is implemented; document with ADR-INFRA-006 comment.

---

### BeyondCorp Identity Model (ADR-INFRA-009)

❌ NEVER write OPA policy that reads `input.parsed_jwt` as the primary identity source.
✅ INSTEAD: read `input.request.http.headers["x-user-roles"]` via `json.unmarshal`.
*Rationale: `parsed_jwt` is base64-decoded without signature verification — trusts unvalidated claims if the edge's `jwt` block is removed.*

❌ NEVER define `deny` as a standalone OPA rule evaluated independently of `allow`.
✅ INSTEAD: gate deny conditions inside `allow`: `allow if { has_recognized_role; not denied }`.
*Rationale: ext_authz evaluates only the `register/authz/allow` decision path; standalone `deny` rules are silently ignored.*

❌ NEVER use string-split to parse `x-user-roles` header values.
✅ INSTEAD: `json.unmarshal(header_val)` — the header carries the array claim as JSON.

---

### External Ingress Datapath (ADR-INFRA-013)

❌ NEVER run Cilium `kubeProxyReplacement` while k3s still starts its own kube-proxy.
✅ INSTEAD: k3s without kube-proxy, Cilium with `kubeProxyReplacement: true` and `k8sServiceHost`/`k8sServicePort`; k3s servicelb (klipper) still assigns the LoadBalancer address.

❌ NEVER add a plaintext :80 content listener on the external Gateway — JWTs and capability URLs are credentials.
✅ INSTEAD: TLS-only on :443; :80 may only ever be a 301 redirect.

❌ NEVER admit Cilium identity `world` with a broad `endpointSelector`, or on the listener port.
✅ INSTEAD: scope the `world` allow to the proxy pods on container port 10443 — the single intended front door. Envoy Gateway serves listener 443 from 10443, and Cilium sees the container port.

---

### Infrastructure Testing (ADR-INFRA-005)

Three tools at three layers; match the tool to the assertion type.

| Layer | Tool | Asserts on | Cluster? |
|---|---|---|---|
| Static policy | conftest (OPA/Rego) | YAML structure: required fields, prohibited patterns, label invariants | No |
| Resource state | chainsaw (Kyverno) | Live resources match expected spec after ArgoCD sync | Yes |
| Behavioural | bats-core | HTTP responses, Envoy `config_dump`, network-isolation probes | Yes |

❌ NEVER assert a structural YAML invariant from a cluster-dependent test.
✅ INSTEAD: conftest, which runs in CI on every PR with no cluster and catches
the regression before merge.

### SpiceDB Runtime (ADR-INFRA-010)

❌ NEVER deploy SpiceDB from a vendor chart.
✅ INSTEAD: the local chart `infra/helm/spicedb`, as an ArgoCD Application in
project `infra` into the `infra` namespace. No official vendor chart exists, so
under ADR-INFRA-016 the chart is authored here and the digest-pinned
`ghcr.io/authzed/spicedb` image is the only external artifact.

❌ NEVER run SpiceDB single-replica.
✅ INSTEAD: `replicaCount: 2` plus a PDB (`minAvailable: 1`). The application
treats any SpiceDB error as 403, which makes it fail-closed, and ADR-INFRA-002
requires ≥ 2 replicas and a PDB of every fail-closed component.

❌ NEVER leave a SpiceDB flow to the namespace default-deny by accident.
✅ INSTEAD: NetworkPolicy names the flows explicitly — inbound from the register
application pod, outbound to PostgreSQL within `infra`. Its two ports serve
different consumers; everything else stays denied.

### SpiceDB Schema Lifecycle (ADR-INFRA-011)

The CI runner pod runs **inside** the cluster and applies the schema over the
cluster network. Five invariants hold whatever CI vendor is used:

1. the runner pod reaches `spicedb.infra:50051` (NetworkPolicy)
2. the runner checks out the repo CI-natively
3. the SpiceDB pre-shared key arrives via a CI secret or a mounted SOPS volume
4. **no kubeconfig or cluster credential is stored outside the cluster**
5. schema and code are atomic — the run that compiles the code applies the schema

❌ NEVER apply the SpiceDB schema from outside the cluster, or store a
kubeconfig anywhere a CI system can read it.
✅ INSTEAD: dispatch to the in-cluster runner; no cluster credential leaves the
cluster.

❌ NEVER put `schema.zed` in this repo.
✅ INSTEAD: the schema lives in the **application** repo and ships in the same
pull request as the Scala code referencing the new permissions. This repo
deploys the SpiceDB runtime only (ADR-INFRA-010).

### Toolchain and Task Running (ADR-INFRA-017)

❌ NEVER pin a tool version in a CI workflow input, or write a command string
into a workflow that a developer runs differently locally.
✅ INSTEAD: `mise.toml` at the repository root is the one place that pins every
host and CI CLI tool to an exact version and defines the task commands. CI
checks out, installs the toolchain via SHA-pinned `jdx/mise-action`, and calls
`mise run <task>` — the same command a developer runs. Per-tool setup actions
(`hashicorp/setup-terraform` and equivalents) are replaced by this pattern.

❌ NEVER resolve a tool through the community asdf plugin registry, an
aggregator, or a mirror.
✅ INSTEAD: a backend that fetches the vendor's own release artifact — `core`,
`aqua:`, or `ubi:`. The chosen backend is recorded in the `mise.toml` approval
record so the resolution path is confirmable. This is ADR-INFRA-012 §2 applied
to the toolchain, not a new rule.

❌ NEVER treat `mise.toml` as outside supply-chain governance.
✅ INSTEAD: exact version per tool with a committed `mise.lock` where the backend
supports checksums — no ranges, no `latest`. Terraform runs in CI at build time
and is **T3**; every other CLI is developer-only and **T4**; `jdx/mise-action` is
T3 and SHA-pinned. Cooldown applies at adoption and each bump (T3 new adoption
14 days, T4 7 days). Each tool carries the §6 approval comment block, which is
project convention at T3/T4 rather than a §6 mandate.

### Multi-Environment Topology (ADR-INFRA-014 — awaiting implementation)

❌ NEVER register one cluster's ArgoCD against another cluster (`argocd cluster add`, remote `destination.server`).
✅ INSTEAD: one ArgoCD instance per cluster; every Application targets `https://kubernetes.default.svc`.

❌ NEVER flip environment-specific values (image provenance, hostname, TLS issuer) in place in a shared `values.yaml`.
✅ INSTEAD: shared `values.yaml` + `values-local.yaml`/`values-hetzner.yaml` overlays for the charts with genuine environment coupling (register, keycloak, frontend, irmin); raw manifests default to `shared/` and split per environment only on real divergence.

---

### SpiceDB Write-Scoping (ADR-INFRA-015 — awaiting implementation)

❌ NEVER share one SpiceDB preshared key across calling components.
✅ INSTEAD: one key per caller (SpiceDB's own secret carries the comma-separated list); each caller holds only its own key in a per-namespace secret.

❌ NEVER admit SpiceDB from any pod other than its callers.
✅ INSTEAD: Cilium admits SpiceDB from the register pod and the runner only. The write gate of §2–§5 is retired. A proxy container in each SpiceDB pod ends mutual TLS and admits each caller to its own calls: register to `POST /v1/permissions/check` and `POST /v1/relationships/write`, the runner to its schema calls (§6). The accepted residual is recorded in §6.

❌ NEVER add a SpiceDB call to register's code without adding it to the proxy's list.
✅ INSTEAD: the call and the proxy's route list change together; otherwise the new call is refused with 403.

---

## When this skill is not enough — read the full ADRs

A distillation cannot carry an **interaction** between two rules: an interaction
is written in neither rule's text and appears only when both apply to the same
change. Coverage completeness does not fix that. So do not wait to notice a gap
— a cross-cutting concern announces itself by *what you are touching*.

| Touching | Read in full |
|---|---|
| A toolchain version, a CI workflow, or a task command | ADR-INFRA-017, ADR-INFRA-012 |
| Replica count, a PDB, or any fail-closed component's availability | ADR-INFRA-002, ADR-INFRA-010 |
| OPA's namespace, its Application, or the Envoy Gateway watch list | ADR-INFRA-002, ADR-INFRA-018, ADR-INFRA-003 |
| Where a Helm chart comes from | ADR-INFRA-016, ADR-INFRA-012, ADR-INFRA-010 |
| The SpiceDB schema or any permission it names | ADR-INFRA-011, ADR-INFRA-010 — and the application repo |
| An L7 control: JWT validation, header stripping, OPA ext_authz, a route or a SecurityPolicy | ADR-INFRA-018, ADR-INFRA-005, ADR-INFRA-009, ADR-INFRA-007 |
| A NetworkPolicy or a cross-namespace flow | ADR-INFRA-018, ADR-INFRA-004 §5, ADR-INFRA-010, ADR-INFRA-013 |
| The Cilium release, the datapath or node encryption | ADR-INFRA-018, ADR-INFRA-013 |
| How a secret is delivered or stored | ADR-INFRA-006, ADR-INFRA-011 |
| A test, or deciding which layer an assertion belongs to | ADR-INFRA-005 |

---

## Known interactions — what no single ADR states

Each row is a trap that exists only between ADRs. This table is the one part of
this skill that is not derivable from the ADRs individually, so a change that
creates a new interaction adds a row here.

| ADRs | The trap |
|---|---|
| 017 × 012 | ADR-INFRA-017 adds **no** supply-chain rules — `mise.toml` is governed entirely by ADR-INFRA-012. Reading 017 alone suggests mise is its own regime; reading 012 alone leaves `mise.toml` out of scope. Sharper still: §6's approval block is formally mandated only at T1/T2, while recording it for the T3/T4 tools in `mise.toml` is project convention — so a strict §6 reading calls those blocks unnecessary and the convention calls their absence a defect. |
| 010 × 002 × the application | SpiceDB's `replicaCount: 2` and PDB are a **security posture, not a performance setting**. The reason lives in the application — it treats any SpiceDB error as 403 — which makes SpiceDB fail-closed, which triggers ADR-INFRA-002's ≥ 2 replicas and PDB "in all environments, including dev". Tuning it down for a local cluster weakens authorization availability, and nothing in the chart says so. |
| 010 × 016 | ADR-INFRA-016 makes a **local chart the default for every workload**, whether or not an official vendor chart exists; its official-chart exception is confined to the bootstrap platform layer installed by Terraform (Cilium, Envoy Gateway, cert-manager, ArgoCD, Image Updater). So finding an official chart for a workload does not open the §2 exception — the local chart stays. |
| 011 × 010 | A permission change spans **two repositories**: `schema.zed` and the Scala code that references it live in the application repo; the SpiceDB runtime lives here. The schema-and-code atomicity invariant is enforced by the application repo's CI run, not by anything in this repo. Looking for the schema here finds nothing, and changing the runtime here does not move the schema. |
| 005 × 018 | ADR-INFRA-005's static conftest layer is where ADR-INFRA-018's edge controls are actually asserted — `gateway.rego` checks the `ClientTrafficPolicy` removes `x-user-id`, `x-user-email` and `x-user-roles`, and `combined/edge.rego` checks one `SecurityPolicy` per route. The one-policy rule needs every manifest at once, so it runs only under `conftest test --combine`; the per-file run never loads it. Change 018's header set without the Rego and the test still passes while the control is wrong. |
| 013 × 018 × 005 | ADR-INFRA-013 §2 fixes the listener at 443, ADR-INFRA-018 §4 makes Cilium enforce container ports, and Envoy Gateway serves listener 443 from container port 10443. A `world` rule on 443 reads as matching 013 and admits nothing; the conftest front-door rule names 10443 for the same reason. |
| 011 × 006 | The SpiceDB pre-shared key has two sanctioned delivery paths — a CI secret, or a mounted SOPS volume. Its handling rules come from ADR-INFRA-006 and its delivery from ADR-INFRA-011, so neither ADR alone tells you whether a given arrangement is correct. |
| 002 × 018 | OPA in `opa-system` is reached by the SecurityPolicies in `register` only when three things hold together: a `ReferenceGrant` in `opa-system` naming the `SecurityPolicy` kind, `opa-system` in Envoy Gateway's watch list, and the Cilium rule on port 9191 across the namespaces. Without the grant or the watch entry the policy's backend does not resolve, and with `failOpen: false` every request on the two OPA-calling routes is refused. Each record states one of the three. |
| 015 × the application | Register's SpiceDB calls are listed twice: in register's code and in the route list of the proxy in each SpiceDB pod. A call added to the code alone is refused with 403, and register treats that as a denied permission, so the failure reads as an authorization result. |
| 007 × the application | The list of API paths exists twice: in the nginx config of the frontend image, built in the `register` repository and used as written by Docker Compose, and in the `HTTPRoute` rules here. A path added to nginx alone reaches the frontend in the cluster, nginx forwards it, and Cilium drops the connection to the register server, so the caller gets an error from nginx. Nothing in either repository's static checks sees the difference; the live test that compares the two lists does. |
| 007 × 018 | Path classes are decided by **route matching**, not by policy evaluation order. Gateway API picks the most specific match, so `/admin` reaches `register-admin` (Deny) and `/w/…` reaches `register-public` only while those routes match exactly what they name. A `PathPrefix` of `/admin/` does not match the request `/admin`, which then falls through to `register-authenticated` and is served to any token holder. Widening `register-public`'s matches serves a protected path with no token. `httproute.rego` pins both routes' matches. |

---

## Escape-Hatch Triggers — Stop and Ask

Any of the following require a `⚠️ Decision Required` before proceeding:

1. Any change to `namespaceResourceWhitelist` or `clusterResourceWhitelist` in an AppProject
2. **Any new external `repoURL`** — apply ADR-INFRA-016 §2 three-condition test before raising; if any condition fails, the answer is a local chart, not a question
3. Widening any security resource: adding a NetworkPolicy allow, widening a route's path matches, adding a public path to `register-public`, setting `jwt.optional` on another route
4. Changing a SOPS secret key name (all consumers break on next sync)
5. Setting `failOpen: true` or removing `failOpen: false` from a `SecurityPolicy` `extAuth`
6. Adding `syncOptions: [Replace=true]` (destructive — deletes and recreates the resource)
7. Deploying a new Application that installs cluster-scoped resources without a dedicated AppProject
8. Removing or weakening any conftest `deny` rule, bats assertion, or OPA unit test
9. Any solution with trade-offs or caveats — including "it works but..."

Format:
```
⚠️ Decision Required
Context: [what was being implemented]
Issue: [what problem arose]
Options: A) … B) … C) …
Trade-off: [value judgement only the user can weigh]
Decision needed: [single specific closed question]
```

---

## ADR Status Interpretation

All ADRs present in `docs/adr/` are live regardless of their "Status:" field.
Deletion is the only form of archival — a file that exists is in force.
Treat every existing ADR document as accepted for alignment purposes.

Current ADRs in force: ADR-INFRA-001 through ADR-INFRA-018, except
ADR-INFRA-008, which is retired and lives in `docs/archive/`. The appendices of
ADR-INFRA-002 and ADR-INFRA-004 are archived there too. ADR-INFRA-004 is partly superseded by ADR-INFRA-018;
only its §5 is in force, and each superseded section is marked where it sits.
ADR-INFRA-015's §2–§5 are retired the same way. `ADR-00X.md` is the authoring
template for a new ADR and is not a decision record.
