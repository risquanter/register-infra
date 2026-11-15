# PLAN-WSS — Workspace separation: one service and one store per workspace, then MirageOS

**Status:** Draft, awaiting approval of its phase structure; later phases carry open decisions by design. Ruled 2026-11-09: WSS-D-1 (A), WSS-D-2 (B), WSS-D-3 (A now, C target), WSS-D-4 (A now, B before a second node), WSS-D-5 (B). Open: WSS-D-6 to WSS-D-9 by design.
**Written:** 2026-11-09
**Depends on:** PLAN-EGC landed (Envoy Gateway at the edge, Cilium on application ports). Nothing here runs on Istio.
**Decision labels:** `WSS-D-<n>`, numbered from 1 in this document.
**Standing ruling applied throughout:** "one SpiceDB per tenant" is weighed in every decision touching the authorization store (session ruling of 2026-11-09).

---

## 1. Goal and end state

Today one register server pod (GraalVM native image) and one Irmin pod serve every workspace. The end state is: for each workspace one register service instance and one Irmin store, each pair reachable only by its own workspace's requests, with the service instance eventually a MirageOS unikernel and the store eventually inside it. The frontend is untouched until everything else has landed.

The four stages, in order, each shipped whole and each leaving a working cluster:

| Stage | Service instance | Store | Entry routing |
|---|---|---|---|
| A — separation | GraalVM native image, one pod per workspace | Irmin container, one per workspace | Envoy Gateway + resolver |
| B — unikernel service | MirageOS unikernel in a tender pod, one per workspace | Irmin container, one per workspace | unchanged |
| C — store inside | MirageOS unikernel | Irmin inside the unikernel (`irmin-mirage-git`), or merged with B if the Irmin GraphQL API in OCaml is the larger task | unchanged |
| D — frontend | unchanged | unchanged | frontend rebuilt or re-pointed last |

Every stage is a separate implementation phase set below. Stage A is specified in full here. Stages B–D are specified to the level the feasibility work supports and carry their open decisions; they are completed in a continuation section of this plan when stage A is landed and the proof of concept of §5.1 has run.

The register repository's work for each stage is named once per stage in §8 and is planned there under that repository's own plan gate; this plan does not specify register code.

## 2. Terms

- **Workspace.** The register term for one tenant's unit of data: a key, a row in the `workspaces` table, a set of risk trees. Defined in `register/docs/user/TERMINOLOGY.md`.
- **Workspace key.** The capability credential (ADR-021 in register): the client presents it in the `/w/{key}` path; the server hashes it and finds the row. The key is the only credential on Layer 0.
- **Workspace id.** The ULID in the row. Register ADR-036 makes it confidential and internal. In this plan it names the per-workspace Kubernetes objects and is never returned to a client.
- **Resolver.** New in this plan. A small lookup service, not a proxy and not in the data path: Envoy Gateway asks it "which workspace does this key belong to?", it hashes the key, finds the row and answers with the workspace id, and Envoy Gateway then routes the request itself. It holds no authority: every workspace instance re-checks the key, so a wrong answer sends a request to an instance that refuses it. Under WSS-D-1 option B it would instead be the proxy in front of the instances; under option A, the recommended one, it is only the lookup.
- **Workspace controller.** New in this plan. A control loop in this repository that makes the cluster match the `workspaces` table: for every row, one register `Deployment`, one Irmin `StatefulSet` with its volume, one `Service` each, one `HTTPRoute`, one `NetworkPolicy` pair. It also keeps a pool of pre-provisioned pairs so a new workspace is served without waiting for a pod to start.
- **Pool.** Pre-created, unclaimed register-plus-Irmin pairs. Workspace creation claims one atomically in the database and the controller labels it with the workspace id.
- **Tender.** The Solo5 host program that runs a MirageOS unikernel: `solo5-hvt` as a KVM guest, `solo5-spt` as a seccomp-confined process. Defined in `register/private-docs/OCAML5-MIRAGEOS-PORT-FEASIBILITY.md`, an untracked file in the register checkout.

## 3. Stage A design — separation on the current images

### 3.1 Request path

```
client ──/w/{key}/…──▶ Envoy Gateway
                          │ extAuth → resolver(key) → header x-register-workspace: <id>; recomputeRoute
                          ▼
                       HTTPRoute ws-<id>  (header match)  ──▶ Service ws-<id>-register:8090
                                                                   │ 8080
                                                                   ▼
                                                            Service ws-<id>-irmin
```

Envoy Gateway's external authorization can add headers to the request and recompute the route on them (`ExtAuth.recomputeRoute`, "clears the route cache and recalculates the routing decision"). The resolver is therefore an ext-auth service, not a proxy in the data path. The header is removed from inbound requests at the gateway, as `x-user-*` is, so a client cannot choose its instance. This is WSS-D-1's option A; option B is the resolver as the proxy itself.

Requests that carry no key — `/workspaces` (bootstrap) and `/health` — route to the pool's bootstrap target (§3.4).

Transport in stage A, from PLAN-EGC EGC-D-3 and EGC-D-6. Envoy Gateway → resolver is TLS from the resolver's first version, with a `BackendTLSPolicy` on the resolver Service. Envoy Gateway → `ws-<id>-register` and `ws-<id>-register` → `ws-<id>-irmin` stay plaintext under the §3.2 Cilium policies in stage A, and the same-node plaintext is recorded in `docs/THREAT-CATALOG.md` at PLAN-EGC phase 6. Stage B closes the first (§5.2) and stage C the second (§5.3).

### 3.2 Per-workspace objects, written out

Written for workspace id `01J…` abbreviated `<id>`; the controller renders them. Images are the current `register-server` and `irmin-prod` images with their current environment, except `IRMIN_URL`, which points at the workspace's own Irmin Service.

```yaml
apiVersion: v1
kind: Service
metadata: { name: ws-<id>-register, namespace: register, labels: { register/workspace: "<id>", register/role: service } }
spec:
  selector: { register/workspace: "<id>", register/role: service }
  ports: [{ port: 8090, targetPort: 8090 }]
---
apiVersion: v1
kind: Service
metadata: { name: ws-<id>-irmin, namespace: register, labels: { register/workspace: "<id>", register/role: store } }
spec:
  selector: { register/workspace: "<id>", register/role: store }
  ports: [{ port: 8080, targetPort: 8080 }]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: ws-<id>, namespace: register }
spec:
  parentRefs: [{ name: register-ingress }]
  rules:
    - matches:
        - headers: [{ type: Exact, name: x-register-workspace, value: "<id>" }]
      backendRefs: [{ name: ws-<id>-register, port: 8090 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: ws-<id>-register, namespace: register }
spec:
  podSelector: { matchLabels: { register/workspace: "<id>", register/role: service } }
  ingress:
    - from: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: envoy-gateway-system } },
               podSelector: { matchLabels: { gateway.envoyproxy.io/owning-gateway-name: register-ingress } } }]
      ports: [{ protocol: TCP, port: 8090 }]
  egress:
    - to:   [{ podSelector: { matchLabels: { register/workspace: "<id>", register/role: store } } }]
      ports: [{ protocol: TCP, port: 8080 }]
    # plus the egress rules every instance keeps: postgresql 5432, spicedb 8080 (infra), dns 53
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: ws-<id>-irmin, namespace: register }
spec:
  podSelector: { matchLabels: { register/workspace: "<id>", register/role: store } }
  ingress:
    - from: [{ podSelector: { matchLabels: { register/workspace: "<id>", register/role: service } } }]
      ports: [{ protocol: TCP, port: 8080 }]
```

The pair of policies is the rule the session named "both directions": the register instance may leave only toward its own store, and the store admits only its own instance. Under PLAN-EGC the port is visible to Cilium, so both rules are enforced on 8080 and not on a tunnel port.

The `Deployment` and `StatefulSet` carry the same labels; the `StatefulSet` has one `volumeClaimTemplate` for Irmin's data directory, size per WSS-D-4.

### 3.3 Resolver

A stateless HTTP service answering Envoy's ext-auth call. Input: the request path. Output: `200` with header `x-register-workspace: <id>`, or `403` when the key hashes to no row. It reads the `workspaces` table through the same hash the register server uses (`WorkspaceKeyCrypto` in register). It caches nothing: a key rotation changes the hash and the next request must find the same row by the new hash, so a per-request lookup is the correctness condition the session recorded. It needs a read-only PostgreSQL role, `register_resolver`, created in `infra/secrets/postgres.enc.yaml`'s init scripts.

WSS-D-2 rules its implementation language. It is the smallest component on the request path and is the first MirageOS candidate in stage B.

### 3.4 Workspace controller and pool

The controller reconciles three sources: the `workspaces` table (truth for which workspaces exist), the pool target size (a value in its chart), and the cluster objects of §3.2. Loop:

1. Count unclaimed pairs (label `register/workspace: unclaimed`). Create pairs until the pool target is met.
2. For every row with no pair: claim one — `UPDATE pool SET workspace_id = $1 WHERE id = (SELECT id FROM pool WHERE workspace_id IS NULL LIMIT 1 FOR UPDATE SKIP LOCKED) RETURNING id` — then relabel its objects and create the `HTTPRoute` and policies.
3. For every pair whose row is gone: delete the objects and the volume per WSS-D-5.

Bootstrap (`POST /workspaces`) today runs inside the register server: create row, create tree, record ownership in SpiceDB. In stage A the gateway routes `/workspaces` to a dedicated bootstrap instance that creates the row and claims a pair; the first `/w/{key}` request is then served by the claimed instance, which creates the tree. Ownership recording follows WSS-D-3. The split of that sequence is register's work and is named in §8.

The controller runs in the `register` namespace with a ServiceAccount allowed to manage `Deployment`, `StatefulSet`, `Service`, `HTTPRoute`, `NetworkPolicy` in that namespace only; the Role is added to `infra/k8s/rbac/roles.yaml`. Kyverno's `inject-seccomp-profile.yaml` applies to the rendered pods unchanged.

### 3.5 Authorization store under "one SpiceDB per tenant"

In stage A a tenant is a workspace. One SpiceDB per workspace would mean one SpiceDB and one PostgreSQL schema per pair. WSS-D-3 weighs that against one shared SpiceDB with the per-caller keys of EGC-D-4. The schema in `register/infra/spicedb/schema.zed` evaluates `owner_team->design_write` inside one instance, so a user who belongs to a team spanning several workspaces needs those workspaces in one instance. That constraint is the deciding fact for WSS-D-3.

## 4. Stage A phases

| Phase | Work | Done when |
|---|---|---|
| A0 | Write ADR-INFRA-019 (per-workspace topology, resolver, controller, pool). Amend ADR-INFRA-010 if WSS-D-3 changes the store layout. Name register's work in `register/docs/dev/TODO.md`. | decisions ruled, ADR merged |
| A1 | Resolver: chart `infra/helm/resolver/`, image built in the register repository (WSS-D-2), `register_resolver` role, SecurityPolicy `register-resolve` attached to a new `HTTPRoute` `register-workspaces` matching `/w/` with `extAuth` to the resolver and `recomputeRoute: true`. | check W-1 |
| A2 | Controller: chart `infra/helm/workspace-controller/`, RBAC, pool table migration, pool target value. | check W-2 |
| A3 | Per-workspace objects rendered by the controller; the single `register` and `irmin` charts reduced to the bootstrap instance and the pool template. | checks W-3, W-4 |
| A4 | Volumes and backups per WSS-D-4, WSS-D-5. | check W-5 |
| A5 | Tests: `tests/bats/workspace-isolation.bats` (W-3, W-4), controller unit tests in its own language, conftest policy for the rendered objects. | `mise run test` green |
| A6 | Documentation per WSS-D-6. | a reader reaches the stage A end state from `START-HERE.md` |

## 5. Stages B–D — specified to the proof of concept

### 5.1 Proof of concept before stage B

From the session's design (recorded in `register/private-docs/OCAML5-MIRAGEOS-PORT-FEASIBILITY.md`, exploratory directions 6–8): a unikernel that answers one symbolic request, run first as `solo5-spt` in an ordinary pod on k3d, then as `solo5-hvt` on a node with `/dev/kvm`. It verifies, in order: a tender runs under the `restricted` or `baseline` Pod Security level; a TAP device plus NAT in an init container routes traffic so Cilium sees it as the pod's traffic (the session's recorded expected failure: TAP traffic enters PREROUTING, not OUTPUT); Envoy Gateway reaches the tender pod's Service; the pair of §3.2 policies holds for a tender pod. Each is a check in §7 (P-1 … P-4). The proof of concept decides WSS-D-7 (hvt or spt per environment) and WSS-D-8 (Kata as a RuntimeClass instead of a tender).

Platform prerequisite, recorded once: `solo5-hvt` and Kata both need KVM on the node. The current local VM has no `/dev/kvm` and Hetzner Cloud offers no nested virtualization, so stage B's hvt path needs a bare-metal or own-server node. Stage A has no such requirement.

Orchestrator, recorded once and not a decision of this plan. Kubernetes supplies four things the stage A design uses: a reconciliation API the workspace controller writes desired objects into, the Gateway API that Envoy Gateway implements, label-based network policy through Cilium, and secret and certificate distribution through cert-manager. Albatross, the MirageOS orchestrator from robur, describes itself as "a minimal orchestration system" whose managed resources "are network interfaces of kind `tap`", with a remote channel that "is a mutually authenticated (with X.509 certificates) TLS connection", and runs Solo5 unikernels only. It replaces the first of the four for unikernels alone and none of the other three. Keycloak, PostgreSQL, SpiceDB, OPA, Envoy and cert-manager are Linux programs in every stage of this plan, so a runtime for Linux processes stays regardless of what runs the unikernels. The stage B question of how a unikernel runs inside Kubernetes is WSS-D-7 and WSS-D-8. A move off Kubernetes after stage D would be a new plan; EGC-D-3's native TLS is the measure this plan keeps so that such a move cannot silently remove encryption.

### 5.2 Stage B — the service instance becomes a unikernel

The controller's pod template for the service role changes to the tender image with the unikernel binary; everything else in §3.2 is unchanged, which is the reason the resolver and controller exist before the port. The unikernel links `ocaml-tls` and serves TLS on 8090 with a certificate from cert-manager mounted through the tender, and the per-workspace `HTTPRoute` gains a `BackendTLSPolicy`; this closes the Envoy Gateway → service connection that PLAN-EGC EGC-D-6 assigns to this stage. Decisions carried: WSS-D-7, WSS-D-8, and the register-side decisions of the feasibility document (its "Open decisions" section), which are register's.

### 5.3 Stage C — the store moves inside, or merges with B

Two shapes. C1: the unikernel links `irmin-mirage-git` and persists to a block device presented by the tender; the Irmin `StatefulSet` of the pair disappears and the volume attaches to the service pod. C2: the Irmin container stays and the unikernel speaks GraphQL to it, which is stage B's shape kept. PLAN-EGC EGC-D-6 assigns the service → Irmin TLS to this stage: under C1 the connection no longer exists, and under C2 the Irmin image is rebuilt to serve TLS, or carries a TLS-terminating second container in the store pod, decided with WSS-D-9. The user has stated C may merge with B if building Irmin's GraphQL API in OCaml is the larger task; that is WSS-D-9, decided after the proof of concept measures both.

### 5.4 Stage D — frontend

The frontend nginx keeps proxying `/w/` and `/workspaces` to a backend address. Through stages A–C that address is the gateway's own Service, so the frontend changes nothing until D. D re-points or rebuilds it and is specified in the continuation section.

## 6. Open decisions

**WSS-D-1 — ruled A on 2026-11-09.** Envoy Gateway routes on the header the resolver sets. The options as presented follow, kept as the record together with the flow comparison in §3.1.
A) Envoy Gateway routes; the resolver is an ext-auth service that sets a header. Pros: no new proxy in the data path; routing is Gateway API objects the controller already writes; the resolver is tiny; under one SpiceDB per tenant the tenant's `HTTPRoute`s can live in the tenant's namespace and attach to the shared `Gateway` through its listener's `allowedRoutes.namespaces` selector, so ownership of routes follows the tenant boundary. Cons: depends on `recomputeRoute` behaving as documented for a header set by ext-auth (check W-1); one `HTTPRoute` per workspace. Example: a request to `/w/abc…` shows in the gateway's access log with `x-register-workspace: 01J…` and upstream `ws-01J…-register`.
B) The resolver is a proxy: it receives every `/w/` request, looks up the row, and forwards the body unchanged to `ws-<id>-register`. Pros: the session's original "front" shape; the first unikernel carries the whole routing step. Cons: a second L7 hop and a second component that must stream bodies and handle errors; Envoy Gateway's routing is reduced to one route.
Recommendation (mine): A, because it keeps one proxy and makes the MirageOS component a pure function of key to id, which is the smallest possible first unikernel.
Fact recorded for the end state: under both options Envoy Gateway terminates TLS and therefore sees every workspace key in plaintext. A unikernel on the routing path adds no security on the key's path while Envoy Gateway is the edge; the only component whose surface the unikernel shrinks is the one holding the database credential and doing the lookup. That is the whole benefit of a unikernel resolver, and it is small. A second fact recorded: a resolver that proxied (option B) would still leave TLS termination, header stripping, JWT validation, path authorization and the OPA call to Envoy Gateway, so option B does not remove Envoy Gateway; removing it would mean reimplementing those five jobs in the resolver, which is the dedicated custom ingress ADR-INFRA-007 rejected.

**WSS-D-2 — ruled B on 2026-11-09.** OCaml, built as a Linux binary in stage A and as a unikernel in stage B. The ruling is the notification `docs/WORKING-INSTRUCTIONS.md` requires before OCaml is generated. The options as presented follow, kept as the record.
A) Scala, GraalVM native, in the register repository, reusing `WorkspaceKeyCrypto`. Pros: the hash is the same code; one build system. Cons: a second native image, ~40 MB class of binary.
B) OCaml, built as a Linux binary now and a unikernel in stage B. Pros: it is the stage B artefact from day one; the hash function is reimplemented once and pinned by a cross-language test vector. Cons: a second toolchain in CI before stage B begins; register's `WORKING-INSTRUCTIONS.md` says to minimise OCaml and to notify before generating it.
Recommendation (mine): B, since the resolver is the component the whole migration is being designed around, and a cross-language hash test vector is the only coupling. Condition: the user's notification rule for OCaml is satisfied by this decision.

**WSS-D-3 — ruled 2026-11-09: A for stage A, C as the recorded target.** Stage A runs one shared SpiceDB with per-caller keys (EGC-D-4) and a Cilium rule admitting SpiceDB only from register pods and the runner. The target is one SpiceDB per tenant, where a tenant is an organisation owning several workspaces, which needs a tenant concept in register's model first; that register design decision is named in §8 and this plan's continuation section renders the per-tenant store when it exists. One SpiceDB per workspace was rejected because `owner_team->design_write` in `register/infra/spicedb/schema.zed` cannot span two instances.

**WSS-D-4 — ruled 2026-11-09: A on k3d and on any single node, B before a second node or before the stage B node, whichever comes first.** Longhorn joins the platform through the ADR-INFRA-012 T1 review, with `open-iscsi` added to the node image and `envs/hetzner/cloud-init.yaml` in the same phase; that phase is written as a continuation of this plan when the node arrives. The options as presented follow, kept as the record.
Goal: where the bytes of each workspace's Irmin store live, and what happens to them when the node that holds them is lost. Irmin writes to an ordinary directory through its `irmin-pack` backend (the default named in `register/containers/prod/Dockerfile.irmin-prod`); this decision is about the volume under that directory, not about Irmin's backend.
A) k3s `local-path` provisioner, present in every k3s install: a directory on the node under `/var/lib/rancher/k3s/storage`, with the PersistentVolume pinned to that node. Pros: nothing to install. Cons: the pod can only run on that node; losing the node loses every workspace store on it; no snapshots. Example: `kubectl get pv` shows each workspace volume with a node affinity to the one node.
B) Longhorn, "a lightweight, reliable and easy-to-use distributed block storage system for Kubernetes" (its own description): each volume is replicated to several nodes, with "recurring snapshots" and "recurring backups to NFS or S3-compatible storage". Its install page states "Longhorn requires Kubernetes >= v1.34" and, for its V1 data engine, that "`open-iscsi` is installed, and the `iscsid` daemon is running on all the nodes". Pros: a volume survives a node; snapshots and an off-cluster backup target. Cons: a T1 platform chart under ADR-INFRA-012 and a new ADR; `open-iscsi` on every node, which the k3d node image and `envs/hetzner/cloud-init.yaml` do not install today; a manager and an engine pod per node; on one node it adds only snapshots and backups over A. Example: `kubectl -n longhorn-system get volumes` lists each workspace volume with its replica count and last backup.
C) The environment's own block storage through a CSI (Container Storage Interface, the plugin standard a storage system implements to serve Kubernetes volumes) driver: `local-path` on k3d, the Hetzner Cloud CSI driver on Hetzner, selected by an overlay value (ADR-INFRA-014). Hetzner's volume page states volumes are 10 GB to 10 TB, attach to "up to 1 server at a time", and "we do not provide Backups or Snapshots for Volumes". Pros: a volume survives the server, since it is a separate Hetzner resource that re-attaches; no per-node packages; one chart smaller than B. Cons: no snapshots and no backups from the provider, so a backup is an application-level job; 10 GB minimum per workspace volume, billed per volume; two storage classes to document.
Fact that bounds option C: a Hetzner Cloud Volume attaches to a Hetzner Cloud server only. §5.1 records that `solo5-hvt` and Kata need KVM, which Hetzner Cloud servers do not offer, so the stage B node is either a Hetzner Cloud server running `solo5-spt` (WSS-D-7) or a dedicated or own server, where the Hetzner CSI driver provisions nothing. Options A and B run on any Linux node.
Recommendation (mine): A on k3d and on any single node, B before a second node or before the stage B node whichever comes first, because Longhorn is the one option of the three that outlives a node and does not depend on who hosts the node; C only if WSS-D-7 rules `solo5-spt` on Hetzner Cloud for every environment, which is not known before the proof of concept. Condition: Longhorn passes the ADR-INFRA-012 T1 review and its `open-iscsi` requirement is added to the node image and `envs/hetzner/cloud-init.yaml` in the same phase.

**WSS-D-5 — ruled B on 2026-11-09.** A deleted workspace's volume is retained for a configurable period and then deleted. The period is the controller chart value `volumeRetention`, read by the controller from its values and applied per workspace at deletion time. Default `720h` (30 days), chosen here as a starting value and reversible by editing the value. The options as presented: A) delete immediately. B) retain for a fixed period then delete. The reaper in register already distinguishes idle from deleted, and a retained volume is the only recovery path, which is why B was recommended.

**WSS-D-6 — documentation shape for the separated cluster.**
Ruled when stage A5 is green, per the user. A) A new document set from the ground up, the Istio-era and single-instance set archived. B) Rewrite the PLAN-EGC set in place. Recorded here so the decision list is complete; not weighed now.

**WSS-D-7, WSS-D-8, WSS-D-9** are the stage B and C decisions of §5 and are ruled after the proof of concept.

## 7. Verification

| Check | Command | Expected |
|---|---|---|
| W-1 resolver routing | `curl -sk https://localhost:8443/w/<key>/trees -o /dev/null -w '%{http_code}'`; gateway access log | `200`; upstream `ws-<id>-register` |
| W-2 pool and claim | `kubectl -n register get deploy -l register/workspace=unclaimed \| wc -l` before and after `POST /workspaces` | count decreases by one; a `ws-<id>` HTTPRoute appears |
| W-3 wrong-store isolation | `kubectl -n register exec deploy/ws-<id1>-register -- wget -qO- --timeout=3 http://ws-<id2>-irmin:8080/` | times out |
| W-4 wrong-key isolation | `/w/<key1>/…` with header `x-register-workspace: <id2>` set by the client | header removed at the gateway; routed by `<key1>` |
| W-5 volume lifecycle | delete a workspace; `kubectl -n register get pvc -l register/workspace=<id>` | present until the WSS-D-5 period, then absent |
| P-1 … P-4 | per §5.1, written when the proof of concept starts | recorded in the continuation section |
| Suite | `mise run test` | exit 0 |

## 8. File inventory — stage A

Created:
- `infra/helm/resolver/` (Chart.yaml, values.yaml, templates: deployment, service, serviceaccount, _helpers.tpl)
- `infra/helm/workspace-controller/` (same layout plus role and rolebinding templates)
- `infra/k8s/gateway/httproute-workspaces.yaml`, `infra/k8s/gateway/securitypolicy-resolve.yaml`
- `infra/argocd/apps/resolver.yaml`, `infra/argocd/apps/workspace-controller.yaml`
- `tests/bats/workspace-isolation.bats`
- `tests/conftest/policy/workspace-objects.rego`
- `docs/adr/ADR-INFRA-019.md`

Modified:
- `infra/helm/register/` (reduced to bootstrap instance and pool template)
- `infra/helm/irmin/` (reduced to pool template)
- `infra/k8s/network-policy/register.yaml`
- `infra/k8s/rbac/roles.yaml`
- `infra/secrets/postgres.enc.yaml` (resolver role; user re-encrypts)
- `infra/argocd/apps/root.yaml`, `infra/argocd/projects/app.yaml`
- `docs/TODO.md`, `docs/START-HERE.md`, tutorial paths per WSS-D-6

Sibling repository `register`, named once per stage. Stage A: split the bootstrap sequence in `WorkspaceLifecycleController` into row creation plus pool claim, with tree creation on first keyed request; a `pool` table migration; the resolver's hash test vector; `IRMIN_URL` already per pod. Stage B: the port per the feasibility document. Stage C: `irmin-mirage-git` or the GraphQL client. Stage D: frontend backend address. Each is a plan under register's own gate and is listed in `register/docs/dev/TODO.md` by phase A0.

## 9. Terminology impact

`register/docs/user/TERMINOLOGY.md`: "workspace" is unchanged in meaning. No entry exists for the resolver, the controller or the pool; this plan uses the descriptive names of §2 and does not propose glossary entries until stage A lands. `docs/GITOPS-OPERATIONS.md` glossary gains rows for "Resolver", "Workspace controller", "Pool" in phase A6.
