# PLAN-WSS — Workspace separation: one service and one store per workspace, then Kata Containers

**Status:** Draft, awaiting approval of its phase structure; later phases carry open decisions by design. Ruled 2026-11-09: WSS-D-1 (A), WSS-D-2 (B), WSS-D-3 (A now, C target), WSS-D-4 (A now, B before a second node), WSS-D-5 (B). Ruled 2026-11-13: the stage after separation runs the separated Scala containers under Kata Containers (§5.0). An OCaml migration is optional and unscheduled, and its order is a multicore Linux binary first, Unikraft later, and a unikernel only once it supports several cores. Open: WSS-D-6 after stage A5; WSS-D-12 to WSS-D-14, added 2026-11-13 with §3.6, which block stage A phases A1 to A3; WSS-D-15, added 2026-11-13, which is prior to all three; WSS-D-16, added 2026-11-13, for stage B. Deferred with the Solo5 unikernel design and not open questions of this plan's stages: WSS-D-7 to WSS-D-11, which were to be ruled on the proof of concept in `register-poc-unikernel/docs/PLAN-POC-UNIKERNEL.md`.
**Unruled premise, recorded 2026-11-13:** the pool of pairs started in advance was never ruled. The user's stated design is that a pair is started when its workspace is created. The pool entered this plan from an assistant recommendation and is now decision WSS-D-15. Every passage that names the pool, a claim or an unclaimed pair holds only under its option B.
**Discussion record, 2026-11-13:** §10 holds what the user stated about Docker Compose, about the Kubernetes development environment and about the OCaml port, and the direction reached on where key resolution and routing are done. It is not a ruling.
**Counterpart:** `register/docs/dev/plans/PLAN-DWI-DEDICATED-WORKSPACE-INSTANCE.md` in the sibling repository `register`, written 2026-11-13. It owns the register server's code for stage A. §3.6 lists every point where the two plans must agree.
**Written:** 2026-11-09
**Depends on:** PLAN-EGC landed (Envoy Gateway at the edge, Cilium on application ports). Nothing here runs on Istio.
**Decision labels:** `WSS-D-<n>`, numbered from 1 in this document.
**Standing ruling applied throughout:** "one SpiceDB per tenant" is weighed in every decision touching the authorization store (session ruling of 2026-11-09).

---

## 1. Goal and end state

Today one register server pod (GraalVM native image) and one Irmin pod serve every workspace. The end state is: for each workspace one register service instance and one Irmin store, each pair reachable only by its own workspace's requests, and each service instance inside its own virtual machine through Kata Containers. Kata Containers is a container runtime that starts each pod inside a small KVM guest with its own Linux kernel, so a pod is separated from the node by hardware virtualization and not by the node's kernel alone. The frontend is untouched.

The two stages, in order, each shipped whole and each leaving a working cluster:

| Stage | Service instance | Store | Entry routing |
|---|---|---|---|
| A — separation | GraalVM native image, one pod per workspace | Irmin container, one per workspace | Envoy Gateway + resolver |
| B — Kata | the same image, its pod started under the Kata runtime class | Irmin container, one per workspace; whether its pod also runs under Kata is WSS-D-16 | unchanged |

Stage A is specified in full here. Stage B is specified in §5.0 to the level that is verified, and its phases are written as a continuation section of this plan when stage A has landed.

After stage B, optional and unscheduled: a migration of the register server to OCaml. The user ruled its order on 2026-11-13. First a multicore Linux binary, which replaces the Scala image inside the same Kata pods. Later Unikraft. A unikernel only once it supports several cores. This plan's earlier stages B to D described a MirageOS unikernel on Solo5, which runs on one core today. That design is kept in §5.1 to §5.5 as a record and is not a stage of this plan.

The register repository's work for each stage is named once per stage in §8 and is planned there under that repository's own plan gate; this plan does not specify register code.

## 2. Terms

- **Workspace.** The register term for one tenant's unit of data: a key, a row in the `workspaces` table, a set of risk trees. Defined in `register/docs/user/TERMINOLOGY.md`.
- **Workspace key.** The capability credential (ADR-021 in register): the client presents it in the `/w/{key}` path; the server hashes it and finds the row. The key is the only credential on Layer 0.
- **Workspace id.** The ULID in the row. Register ADR-036 makes it confidential and internal. In this plan it names the per-workspace Kubernetes objects and is never returned to a client.
- **Resolver.** New in this plan. A small lookup service, not a proxy and not in the data path: Envoy Gateway asks it "which workspace does this key belong to?", it hashes the key, finds the row and answers with the workspace id, and Envoy Gateway then routes the request itself. It holds no authority: every workspace instance re-checks the key, so a wrong answer sends a request to an instance that refuses it. Under WSS-D-1 option B it would instead be the proxy in front of the instances; under option A, the recommended one, it is only the lookup.
- **Workspace controller.** New in this plan. A control loop in this repository that makes the cluster match the `workspaces` table: for every row, one register `Deployment`, one Irmin `StatefulSet` with its volume, one `Service` each, one `HTTPRoute`, one `NetworkPolicy` pair. It also keeps a pool of pre-provisioned pairs so a new workspace is served without waiting for a pod to start.
- **Pool.** Pre-created, unclaimed register-plus-Irmin pairs. Workspace creation claims one atomically in the database and the controller labels it with the workspace id. The pool is not ruled. It exists only under WSS-D-15 option B.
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

Requests that carry no key — `/workspaces` (bootstrap) and `/health` — route to a target that WSS-D-13 decides.

Transport in stage A, from PLAN-EGC EGC-D-3 and EGC-D-6. Envoy Gateway → resolver is TLS from the resolver's first version, with a `BackendTLSPolicy` on the resolver Service. Envoy Gateway → `ws-<id>-register` and `ws-<id>-register` → `ws-<id>-irmin` stay plaintext under the §3.2 Cilium policies in stage A, and the same-node plaintext is recorded in `docs/THREAT-CATALOG.md` at PLAN-EGC phase 6. PLAN-EGC's EGC-D-6 assigned the closing of the first to this plan's unikernel service stage (§5.2) and of the second to its store stage (§5.3). Both stages are deferred as of 2026-11-13, so neither connection has a stage that closes it. That is a contradiction with EGC-D-6 as ruled, and it waits for the user's re-ruling of EGC-D-6. The posture itself is not open: EGC-D-3 ruled native TLS with the client verifying the server's certificate, and PLAN-EGC states that EGC-D-6 "fixes where it is paid for". So the open question is which stage adds TLS to these two connections, not whether. The user recalled on 2026-11-13 a decision for mutual TLS everywhere without a service mesh. Neither plan records one in those terms, and the question is left open.

### 3.2 Per-workspace objects, written out

Written for workspace id `01J…` abbreviated `<id>`; the controller renders them. A Kubernetes `Service` name must be lower case, and a ULID (Universally Unique Lexicographically Sortable Identifier, the 26-character format of register's identifiers) is upper case, so every object name below uses the lower-case form of `<id>`. Whether `<id>` is the workspace identifier, as written here, or the identifier of the pair is WSS-D-12. Images are the current `register-server` and `irmin-prod` images with their current environment, except `IRMIN_URL`, which points at the workspace's own Irmin Service.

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

Open point found in the consistency sweep of 2026-11-13. The `403` above differs from the register server, which answers an unknown key with an opaque `404` (counterpart plan §4.4, register ADR-035). A client would then see `404` on Docker Compose and `403` in the cluster for the same unknown key. The resolver should answer `404`. Unverified: that Envoy Gateway passes the ext-auth service's own status code to the client on a denial. The check is one request with an unknown key in W-1.

WSS-D-2 rules its implementation language. It is the smallest component on the request path.

### 3.4 Workspace controller and pool

The controller reconciles three sources: the `workspaces` table (truth for which workspaces exist), the pool target size (a value in its chart), and the cluster objects of §3.2. Loop:

1. Count unclaimed pairs (label `register/workspace: unclaimed`). Create pairs until the pool target is met.
2. For every pair claimed since the last pass: relabel its objects and create the `HTTPRoute` and policies. Under WSS-D-12 option B this step is empty, because the objects exist from the pair's creation. The controller does not claim. A claim creates nothing: it is one database update that marks an already running pooled pair as belonging to a workspace. It is made by the register instance that handles `POST /workspaces`, in the transaction that creates the workspace row, so that no workspace row exists without a pair. Which instance that is, a dedicated bootstrap instance or a pooled one, is WSS-D-13.
3. For every pair whose workspace is gone: delete the objects and the volume per WSS-D-5.

Bootstrap (`POST /workspaces`) today runs inside the register server: create row, create tree, record ownership in SpiceDB. With one store per workspace the tree must be written by the instance that owns the workspace. Which instance receives `/workspaces`, and whether the response keeps its first tree, is register's decision in its counterpart plan. Its three shapes and what each needs from this repository are WSS-D-13. Ownership recording follows WSS-D-3.

The controller runs in the `register` namespace with a ServiceAccount allowed to manage `Deployment`, `StatefulSet`, `Service`, `HTTPRoute`, `NetworkPolicy` in that namespace only; the Role is added to `infra/k8s/rbac/roles.yaml`. Kyverno's `inject-seccomp-profile.yaml` applies to the rendered pods unchanged.

### 3.5 Authorization store under "one SpiceDB per tenant"

In stage A a tenant is a workspace. One SpiceDB per workspace would mean one SpiceDB and one PostgreSQL schema per pair. WSS-D-3 weighs that against one shared SpiceDB with the per-caller keys of EGC-D-4. The schema in `register/infra/spicedb/schema.zed` evaluates `owner_team->design_write` inside one instance, so a user who belongs to a team spanning several workspaces needs those workspaces in one instance. That constraint is the deciding fact for WSS-D-3.

### 3.6 Agreement with the register server's plan

The register server's side of stage A is planned in `register/docs/dev/plans/PLAN-DWI-DEDICATED-WORKSPACE-INSTANCE.md`. That plan calls the identity of one pair a *slot* and records slots in a `pool` table. Its §7 states seven points of agreement. Each is restated here from this repository's side.

| # | Point | What this plan must provide |
|---|---|---|
| I-1 | Slot format | The controller generates a ULID per pair. Object names use its lower-case form under WSS-D-12 option B. Under option A they use the workspace identifier, as §3.2 is written. |
| I-2 | The `pool` table | Register's migration creates it. The controller inserts one row per pair and deletes the row with the pair. Phase A2 therefore carries no migration. |
| I-3 | Resolver lookup | The resolver returns the slot of the claimed, unreleased `pool` row whose workspace has the matching `key_hash`. The hash is SHA-256 over the UTF-8 key in lower-case hex. Returning the slot holds under WSS-D-12 option B. Under option A the resolver returns the workspace identifier, as §3.3 is written. |
| I-4 | Bootstrap routing | Per WSS-D-13. |
| I-5 | Removal | A pair's register instance marks its own slot released when its workspace is evicted or deleted. The controller removes pairs whose slot is released and applies WSS-D-5 to the volume. Loop step 3 reads that mark. |
| I-6 | Environment of a service pod | `REGISTER_WORKSPACE_TENANCY=dedicated`, `REGISTER_WORKSPACE_SLOT=<slot>`, `REGISTER_WORKSPACE_STORE_BACKEND=postgres`, `IRMIN_URL`. The slot value is fixed for the life of the pair. |
| I-7 | Database logins | Per WSS-D-14. |

A pair's register instance does not read the routing header. It finds its workspace from its own slot and refuses every other key, so a request routed to the wrong instance is refused there.

## 4. Stage A phases

| Phase | Work | Done when |
|---|---|---|
| A0 | Write ADR-INFRA-019 (per-workspace topology, resolver, controller, pool). Amend ADR-INFRA-010 if WSS-D-3 changes the store layout. Name register's work in `register/docs/dev/TODO.md`. | decisions ruled, ADR merged |
| A1 | Resolver: chart `infra/helm/resolver/`, image built in the register repository (WSS-D-2), `register_resolver` role, SecurityPolicy `register-resolve` attached to a new `HTTPRoute` `register-workspaces` matching `/w/` with `extAuth` to the resolver and `recomputeRoute: true`. | check W-1 |
| A2 | Controller: chart `infra/helm/workspace-controller/`, RBAC, pool target value. The `pool` table comes from register's migration (§3.6, I-2). | check W-2 |
| A3 | Per-workspace objects rendered by the controller; the single `register` and `irmin` charts reduced to the pool template, and to a bootstrap instance under WSS-D-13 option A only. | checks W-3, W-4 |
| A4 | Volumes and backups per WSS-D-4, WSS-D-5. | check W-5 |
| A5 | Tests: `tests/bats/workspace-isolation.bats` (W-3, W-4), controller unit tests in its own language, conftest policy for the rendered objects. | `mise run test` green |
| A6 | Documentation per WSS-D-6. | a reader reaches the stage A end state from `START-HERE.md` |

## 5. Stage B, and the deferred unikernel design

### 5.0 Stage B — the separated containers under Kata Containers

Ruled 2026-11-13. Stage B changes how a pair's pods are started and nothing about what they run.

**What changes.** The cluster gains a `RuntimeClass` object, named `kata` here, which tells Kubernetes to start a pod through the Kata runtime. The controller's pod template for the service role gains `runtimeClassName: kata`. The image, its environment, the `Service`, the `HTTPRoute` and the two `NetworkPolicy` objects of §3.2 stay as they are. The register server needs no change.

**What it adds.** Today a service pod is a Linux process confined by the node's kernel. Under Kata the same process runs inside a KVM guest with its own kernel. A process that escapes its container then reaches the guest kernel and not the node.

**Prerequisites.** Kata needs KVM on the node, as §5.1 records. On k3d the node is a Docker container, so `/dev/kvm` must exist on the host and be passed into it. Measured on the development machine on 2026-11-13: `/dev/kvm` does not exist and the CPU reports neither `vmx` nor `svm`. Kata cannot run there. The user stated on 2026-11-13 that development moves to a different machine, so KVM on that machine is the prerequisite to confirm. Hetzner Cloud offers none, so a Hetzner Cloud environment is not a stage B environment.

**Unverified, each with its check.**
- Kata installs as a runtime class on k3s inside k3d. Check: one pod with `runtimeClassName: kata` reaches Ready and `uname -r` inside it differs from the node's.
- The Cilium policies of §3.2 apply to a Kata pod. Check: W-3 and W-4 against a Kata pod.
- A `local-path` volume mounts into a Kata pod, which matters only under WSS-D-16 option B. Check: an Irmin pod under Kata writes and re-reads its data directory across a restart.
- The `restricted` Pod Security level and Kyverno's `inject-seccomp-profile.yaml` admit a Kata pod unchanged. Check: the pod of the first check is created in the `register` namespace.
- The memory and CPU each Kata pod adds. Check: node memory before and after ten idle Kata pods.

**What stage B does not settle.** The two plaintext connections of §3.1 stay plaintext unless EGC-D-6 is re-ruled.

### 5.1 Proof of concept for the deferred Solo5 design

Sections 5.1 to 5.5 describe the MirageOS unikernel on Solo5 that this plan's stages B to D were before 2026-11-13. They are kept as the record of that design. Where they say stage B, C or D they mean that design's steps and not this plan's stage B. Nothing in stage A or in §5.0 depends on them or on the proof of concept.

The proof of concept is its own project, a sibling repository of this one, specified in `register-poc-unikernel/docs/PLAN-POC-UNIKERNEL.md`; it brings up its own cluster and depends on nothing in stage A. Stage B starts when that document's results section is filled. WSS-D-7 to WSS-D-11 are ruled on those results.

Platform prerequisite for stage B, recorded once: `solo5-hvt` and Kata both need KVM on the node, and the tender pod needs a device plugin for `/dev/kvm`, the one the proof of concept installs and reviews. Hetzner Cloud offers no nested virtualization, so a Hetzner Cloud environment runs `solo5-spt` or is not a stage B environment; that is WSS-D-7. Stage A has no such requirement.

Orchestrator, recorded once and not a decision of this plan. Kubernetes supplies four things the stage A design uses: a reconciliation API the workspace controller writes desired objects into, the Gateway API that Envoy Gateway implements, label-based network policy through Cilium, and secret and certificate distribution through cert-manager. Albatross, the MirageOS orchestrator from robur, describes itself as "a minimal orchestration system" whose managed resources "are network interfaces of kind `tap`", with a remote channel that "is a mutually authenticated (with X.509 certificates) TLS connection", and runs Solo5 unikernels only. It replaces the first of the four for unikernels alone and none of the other three. Keycloak, PostgreSQL, SpiceDB, OPA, Envoy and cert-manager are Linux programs in every stage of this plan, so a runtime for Linux processes stays regardless of what runs the unikernels. The stage B question of how a unikernel runs inside Kubernetes is WSS-D-7 and WSS-D-8. A move off Kubernetes after stage D would be a new plan; EGC-D-3's native TLS is the measure this plan keeps so that such a move cannot silently remove encryption.

### 5.2 Stage B — the service instance becomes a unikernel

The controller's pod template for the service role changes to the tender image with the unikernel binary; everything else in §3.2 is unchanged, which is the reason the resolver and controller exist before the port. The unikernel links `ocaml-tls` and serves TLS on 8090 with a certificate from cert-manager mounted through the tender, and the per-workspace `HTTPRoute` gains a `BackendTLSPolicy`; this closes the Envoy Gateway → service connection that PLAN-EGC EGC-D-6 assigns to this stage. Decisions carried: WSS-D-7, WSS-D-8, WSS-D-10, WSS-D-11, and the register-side decisions of the feasibility document (its "Open decisions" section), which are register's.

### 5.3 Stage C — the store moves inside, or merges with B

Two shapes. C1: the unikernel links `irmin-mirage-git` and persists to a block device presented by the tender; the Irmin `StatefulSet` of the pair disappears and the volume attaches to the service pod. C2: the Irmin container stays and the unikernel speaks GraphQL to it, which is stage B's shape kept. PLAN-EGC EGC-D-6 assigns the service → Irmin TLS to this stage: under C1 the connection no longer exists, and under C2 the Irmin image is rebuilt to serve TLS, or carries a TLS-terminating second container in the store pod, decided with WSS-D-9. The user has stated C may merge with B if building Irmin's GraphQL API in OCaml is the larger task; that is WSS-D-9, decided after the proof of concept measures both.

### 5.4 Stage D — frontend

The frontend nginx keeps proxying `/w/` and `/workspaces` to a backend address. Through stages A–C that address is the gateway's own Service, so the frontend changes nothing until D. D re-points or rebuilds it and is specified in the continuation section.

### 5.5 The `solo5-hvt` stack of one workspace, mapped

One workspace on one node, with the register service and the Irmin store each in its own unikernel. Each layer runs the one above it. The shape shown, Irmin in its own unikernel, is neither C1 nor C2 of §5.3; it is recorded as a map of the layers, and joins WSS-D-9 if it is to be weighed. Ports 8090 and 8080 are the listeners of the current register and Irmin images. Addresses A and B stand for the two pod addresses Cilium assigns.

```
┌──────────────────────────────────────────────────────────────────────────────┐
│ node hardware: CPU with VT-x/AMD-V, RAM, disk, NIC                            │
│ KVM needs the virtualization extensions; a Hetzner Cloud VM has none         │
├──────────────────────────────────────────────────────────────────────────────┤
│ node Linux kernel (the only Linux kernel on the node)                        │
│  • KVM module: creates and runs hardware-isolated guests on request          │
│  • namespaces + cgroups: what makes a process a container                    │
│  • Cilium's eBPF programs: label-based firewall between pods, WireGuard      │
│  • TAP devices: virtual NICs a userspace program reads and writes            │
├──────────────────────────────────────────────────────────────────────────────┤
│ node daemons (ordinary Linux processes)                                      │
│  kubelet ── containerd ── runc        Cilium agent        k3s server         │
│  starts pods            puts processes into namespaces/cgroups               │
├─────────────────────────────────────┬────────────────────────────────────────┤
│ pod ws-01J-register                 │ pod ws-01J-irmin                       │
│ labels: workspace=01J, role=service │ labels: workspace=01J, role=store      │
│ one network namespace, address A    │ one network namespace, address B       │
│                                     │ PersistentVolume mounted at /data      │
│ ┌─ init container (exits) ────────┐ │ ┌─ init container (exits) ───────────┐ │
│ │ creates tap0, forwards eth0:8090│ │ │ creates tap0, forwards eth0:8080   │ │
│ │ ⇄ tap0 so the guest's traffic   │ │ │ ⇄ tap0                             │ │
│ │ is the pod's traffic to Cilium  │ │ │                                    │ │
│ └─────────────────────────────────┘ │ └────────────────────────────────────┘ │
│ ┌─ container: tender ─────────────┐ │ ┌─ container: tender ────────────────┐ │
│ │ process: solo5-hvt              │ │ │ process: solo5-hvt                 │ │
│ │  --net:service=tap0             │ │ │  --net:service=tap0                │ │
│ │  register.hvt                   │ │ │  --block:store=/data/irmin.img     │ │
│ │ opens /dev/kvm, allocates guest │ │ │  irmin.hvt                         │ │
│ │ RAM, one thread per vCPU, copies│ │ │ same, plus: reads/writes the image │ │
│ │ packets tap0 ⇄ guest NIC        │ │ │ file when the guest touches its    │ │
│ │                                 │ │ │ block device                       │ │
│ │ ┌─ KVM guest (no Linux) ──────┐ │ │ │ ┌─ KVM guest (no Linux) ─────────┐ │ │
│ │ │ register.hvt                │ │ │ │ │ irmin.hvt                      │ │ │
│ │ │  solo5 bindings: boot, clock│ │ │ │ │  solo5 bindings                │ │ │
│ │ │   one NIC, console          │ │ │ │ │   one NIC, one block device    │ │ │
│ │ │  OCaml 5 runtime            │ │ │ │ │  OCaml 5 runtime               │ │ │
│ │ │  mirage-tcpip: IP, TCP, DNS │ │ │ │ │  mirage-tcpip                  │ │ │
│ │ │  ocaml-tls: TLS client and  │ │ │ │ │  ocaml-tls: TLS server         │ │ │
│ │ │   server                    │ │ │ │ │  HTTP server + irmin-graphql   │ │ │
│ │ │  HTTP server on 8090        │ │ │ │ │   on 8080                      │ │ │
│ │ │  register domain + services │ │ │ │ │  irmin-mirage-git store, made │ │ │
│ │ │  GraphQL client → B:8080    │ │ │ │ │   durable on the block device  │ │ │
│ │ │  gRPC client → SpiceDB      │ │ │ │ │   (mechanism: the proof's P-5) │ │ │
│ │ └─────────────────────────────┘ │ │ │ └────────────────────────────────┘ │ │
│ └─────────────────────────────────┘ │ └────────────────────────────────────┘ │
└─────────────────────────────────────┴────────────────────────────────────────┘
        ▲ 8090 from Envoy Gateway only          ▲ 8080 from pod A only
        (Cilium rule on the label pair)         (Cilium rule on the label pair)
```

**What each layer contributes.** The node kernel is the one Linux kernel in the picture. It makes the two tenders into containers, runs Cilium's firewall and WireGuard on every packet between pods, and through KVM (Kernel-based Virtual Machine, the Linux module that runs hardware-isolated guests) lends each tender a guest. Nothing inside a guest is Linux.

The tender is the only process in its container. It is an ordinary program, so `runc` confines it like any other, and the pod's cgroup caps the guest's memory and CPU because they are the tender's. The tender has two duties. It moves packets between the TAP device (a virtual network interface a userspace program reads and writes) and the guest's virtual NIC. For Irmin it also moves disk blocks between the guest's virtual block device and the image file on the PersistentVolume. Everything the guest knows about the outside world passes through those two channels.

The init container exists because of Cilium. Cilium sees traffic on the pod's `eth0`. The guest's traffic appears on `tap0`. The init container wires the two together so a packet from the guest leaves through `eth0` with the pod's address and Cilium's label rule applies to it. This is the proof of concept's check P-2 (`register-poc-unikernel/docs/PLAN-POC-UNIKERNEL.md`); the recorded expected failure is that TAP traffic enters the kernel on the PREROUTING hook, not OUTPUT.

Inside each guest, the layers below the application are libraries linked into the binary, not services. The TCP/IP stack, TLS, the HTTP server and, for Irmin, the on-disk store are OCaml code in the same address space as the application. There is no process table, no filesystem unless the application links one, and no shell.

The two guests differ in one device. The register guest has a NIC only and holds no state, so its pod can be recreated anywhere. The Irmin guest has a block device backed by one file on the workspace's volume. Irmin's README lists `irmin-pack` as a "compressed, on-disk, POSIX backend" and `irmin-mirage-git` as "Git compatible storage for MirageOS", so the store inside a guest is `irmin-mirage-git`, and how it is made durable on a Solo5 block device is a mechanism the proof of concept must show (its check P-5, `register-poc-unikernel/docs/PLAN-POC-UNIKERNEL.md`). Irmin in its own unikernel therefore needs a GraphQL server inside the guest: with the store in a separate machine, the register guest reaches it over the network only, as it reaches the Linux Irmin container today.

**How a request flows through it.** Envoy Gateway, having consulted the resolver, opens a TLS connection to address A on 8090. The packet crosses the node kernel, where Cilium checks that the source carries the gateway label and the destination carries `workspace=01J, role=service`. It enters pod A's namespace on `eth0`, is forwarded to `tap0`, is read by the tender, and is written into the guest's NIC. Inside the register guest, `mirage-tcpip` reassembles the stream, `ocaml-tls` decrypts it, the HTTP server parses the request, and the register code decides it needs a tree from the store. It opens a TLS connection to address B on 8080, which leaves by the reverse path, crosses the kernel where Cilium checks the pair `role=service → role=store` for the same workspace, and enters the Irmin guest, whose GraphQL server reads the tree from its block device through the second tender. The answer retraces both paths. At no point did either application issue a Linux system call: the tenders did, on their behalf, for packets and blocks only.

## 6. Open decisions

**WSS-D-1 — ruled A on 2026-11-09.** Envoy Gateway routes on the header the resolver sets. The options as presented follow, kept as the record together with the flow comparison in §3.1.
A) Envoy Gateway routes; the resolver is an ext-auth service that sets a header. Pros: no new proxy in the data path; routing is Gateway API objects the controller already writes; the resolver is tiny; under one SpiceDB per tenant the tenant's `HTTPRoute`s can live in the tenant's namespace and attach to the shared `Gateway` through its listener's `allowedRoutes.namespaces` selector, so ownership of routes follows the tenant boundary. Cons: depends on `recomputeRoute` behaving as documented for a header set by ext-auth (check W-1); one `HTTPRoute` per workspace. Example: a request to `/w/abc…` shows in the gateway's access log with `x-register-workspace: 01J…` and upstream `ws-01J…-register`.
B) The resolver is a proxy: it receives every `/w/` request, looks up the row, and forwards the body unchanged to `ws-<id>-register`. Pros: the session's original "front" shape; the first unikernel carries the whole routing step. Cons: a second L7 hop and a second component that must stream bodies and handle errors; Envoy Gateway's routing is reduced to one route.
Recommendation (mine): A, because it keeps one proxy and makes the MirageOS component a pure function of key to id, which is the smallest possible first unikernel.
Fact recorded for the end state: under both options Envoy Gateway terminates TLS and therefore sees every workspace key in plaintext. A unikernel on the routing path adds no security on the key's path while Envoy Gateway is the edge; the only component whose surface the unikernel shrinks is the one holding the database credential and doing the lookup. That is the whole benefit of a unikernel resolver, and it is small. A second fact recorded: a resolver that proxied (option B) would still leave TLS termination, header stripping, JWT validation, path authorization and the OPA call to Envoy Gateway, so option B does not remove Envoy Gateway; removing it would mean reimplementing those five jobs in the resolver, which is the dedicated custom ingress ADR-INFRA-007 rejected.

**WSS-D-2 — ruled B on 2026-11-09.** OCaml, built as a Linux binary in stage A and as a unikernel in stage B. The ruling of 2026-11-13 overwrites the second half: the resolver stays a Linux binary, because no unikernel stage is scheduled. The language stays OCaml as ruled. The advantage option B listed, "it is the stage B artefact from day one", no longer exists. The ruling is the notification `docs/WORKING-INSTRUCTIONS.md` requires before OCaml is generated. The options as presented follow, kept as the record.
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

**WSS-D-16 — whether the store pod also runs under Kata in stage B.**
A pair has two pods: the register server and Irmin. §5.0 puts the server under Kata. The server is the pod that parses client input. Irmin is reached only by its own server, through the policy pair of §3.2.
A) Server only. One virtual machine per workspace. Irmin stays an ordinary container on a `local-path` volume. Example: an attacker who takes over a server process is inside a guest, and the Irmin pod it can reach is its own workspace's.
B) Server and store. Two virtual machines per workspace. The store's data directory must then be mounted into a guest. Example: the same attacker, having also taken over its own Irmin through GraphQL, is still inside a guest.
Unverified for B: a `local-path` volume inside a Kata pod, and the added memory per pod. Both checks are in §5.0. No recommendation until they have run.

**WSS-D-7 to WSS-D-11 are deferred with the Solo5 design of §5.1 to §5.5 and are not open questions of stage A or stage B.** They are kept below as the record.

**WSS-D-7, WSS-D-8, WSS-D-9** are the stage B and C decisions of §5 and are ruled on the proof of concept's results (`register-poc-unikernel/docs/PLAN-POC-UNIKERNEL.md` §8; its POC-D-3 carries the `hvt` and `spt` numbers for WSS-D-7).

**WSS-D-10 — namespace and Pod Security level of the workspace pods at stage B.** Ruled on the proof of concept's P-1 result and its POC-D-1 (`register-poc-unikernel/docs/PLAN-POC-UNIKERNEL.md`). The init container that creates the TAP needs `NET_ADMIN`, which the `restricted` level forbids and `baseline` allows. `register` enforces `restricted`, and EGC-D-1 placed the Envoy proxy there for that reason. Options to be weighed on that result: A) the workspace pods move to a namespace at `baseline`, one for all workspaces or one per tenant, with the §3.2 policies rewritten for the namespace boundary. B) the TAP is attached without a capability in the pod, by a mechanism P-1 may find. Stage B's "everything else in §3.2 is unchanged" holds only under B.

**WSS-D-11 — certificate delivery and renewal for a guest.** Ruled on the proof of concept's P-7 result and its POC-D-2 (`register-poc-unikernel/docs/PLAN-POC-UNIKERNEL.md`). A guest has no filesystem and no Secret mount. The proof tries a second block device written from the cert-manager Secret by the init container. Renewal means the guest must re-read the device or restart; which, and on what signal, is this decision.

**WSS-D-15 — whether a pair is started when its workspace is created, or taken from pairs started in advance.**
This decision is prior to WSS-D-12, WSS-D-13 and WSS-D-14, and to the bootstrap decision in register's counterpart plan. Provenance: on 2026-11-08 the user stated the requirement as "the ability … to start up a new one for a new workspace". The pool was the assistant's recommendation in an unruled section of `register/private-docs/OCAML5-MIRAGEOS-PORT-FEASIBILITY.md` and was written into §2 and §3.4 of this plan on 2026-11-09 without being put to the user.
A) Started on creation. The controller sees a new workspace row and starts one register instance, one Irmin store and its volume. Pros: nothing runs for workspaces that do not exist; no pool table, no claim, no unclaimed state; a pair's objects can carry the workspace's name from the start, which settles WSS-D-12. Cons: a workspace is usable only after its pod and volume are ready, so creation either waits that long or answers before the first tree can be written; the second changes what the creation response contains. Example: a user creates a workspace and waits for the pair to start, or is shown the workspace before its first tree exists.
B) Taken from a pool. Pairs are started in advance and one is assigned at creation, as §3.4 describes. Pros: creation is as fast as today and can write the first tree in the same request. Cons: every pooled pair holds memory, a CPU request and a volume while unused; when the pool is empty, creation is refused until the controller refills it; the pool table, the claim and the unclaimed state are additional parts. Example: a user creates a workspace and it answers at once, while idle pairs run for workspaces nobody has created.
Unverified premise of B's advantage: how long a pair takes to start. The check is the time from applying one pair's objects to both pods ready, on the k3d cluster.
Recommendation: none until that time is measured. The assistant's earlier preference for B rested on the assumption that the start takes longer than a user will wait.

**WSS-D-12 — whether a pair's objects are named for the workspace or for the pair.**
A pair exists in the pool before any workspace uses it. §3.2 names its objects for the workspace, which it does not have yet.
A) Named for the workspace, as §3.2 is written. At claim the controller relabels the objects and creates the `HTTPRoute` and the policies. Pros: an operator reads the workspace identifier directly off the objects. Cons: the route does not exist until the controller's next pass, so the client's first `/w/{key}` request after bootstrap can arrive before it and fail. Example: a user creates a workspace and the page's first load of its tree answers 404 until the controller has run.
B) Named for the pair's own identifier, which register's counterpart plan calls the slot. Every object of §3.2 is created with the pair and never renamed. The resolver answers with the slot, and the header carries the slot. Pros: a claim is one database update and the route already exists; loop step 2 is empty. Cons: the workspace behind an object is found through the `pool` table, not from its name. Example: a user creates a workspace and the first `/w/{key}` request is routed at once. Check W-2's expected output then reads "the pool row gains a workspace" in place of "a `ws-<id>` HTTPRoute appears".
Recommendation (mine): B, because it removes the window between claim and routing and gives the controller nothing to do on the request path.

**WSS-D-13 — what `/workspaces` is routed to.** This follows register's decision on bootstrap in its counterpart plan (its DWI-D-1) and is ruled with it. What each of its options needs here:
A) A dedicated bootstrap instance that calls the claimed instance. Needs a second `Deployment` of the register image, and a network policy admitting it to every service pod. The second weakens §3.2's rule that a service pod admits only the gateway.
B) The client creates the first tree in a second request. Needs nothing beyond §3.2. `/workspaces` goes to any instance that can write the workspace row.
C) An unclaimed instance claims itself. Needs a `Service` selecting unclaimed service pods, kept current by the controller, and a retry on another instance when a just-claimed one refuses. Unverified: that Envoy Gateway's `BackendTrafficPolicy` retry picks a different endpoint. The check is one request against two unclaimed pods with the first forced to refuse.
Register's plan recommended C and withdrew that on 2026-11-13, because the retry premise above is unverified. No option is ranked until the check has run. §3.4's earlier text described A.

**WSS-D-14 — one database login per pair.** This follows register's decision on database logins in its counterpart plan (its DWI-D-2) and is ruled with it. Today every instance shares one login that can write every workspace's row. Under register's option B each pair gets its own login, limited by row-level security to its own workspace. That needs the controller to create a PostgreSQL role per pair, a `Secret` per pair holding its password, and a privilege on the controller's own login to create roles. That privilege is the new exposure to weigh: the controller becomes able to create database logins. Under register's option A nothing is needed here except a `docs/THREAT-CATALOG.md` entry for the shared login.


## 7. Verification

| Check | Command | Expected |
|---|---|---|
| W-1 resolver routing | `curl -sk https://localhost:8443/w/<key>/trees -o /dev/null -w '%{http_code}'`; gateway access log | `200`; upstream `ws-<id>-register` |
| W-2 pool and claim | `kubectl -n register get deploy -l register/workspace=unclaimed \| wc -l` before and after `POST /workspaces` | count decreases by one; a `ws-<id>` HTTPRoute appears |
| W-3 wrong-store isolation | `kubectl -n register exec deploy/ws-<id1>-register -- wget -qO- --timeout=3 http://ws-<id2>-irmin:8080/` | times out |
| W-4 wrong-key isolation | `/w/<key1>/…` with header `x-register-workspace: <id2>` set by the client | header removed at the gateway; routed by `<key1>` |
| W-5 volume lifecycle | delete a workspace; `kubectl -n register get pvc -l register/workspace=<id>` | present until the WSS-D-5 period, then absent |
| Proof of concept | the checks P-0 to P-10 of `register-poc-unikernel/docs/PLAN-POC-UNIKERNEL.md` §6 | deferred with the Solo5 design; not a gate for stage A or stage B |
| Stage B | the five checks of §5.0 | each passes; stage B's phases are then written as a continuation section here |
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
- `infra/helm/register/` (reduced to the pool template, and to a bootstrap instance under WSS-D-13 option A only)
- `infra/helm/irmin/` (reduced to pool template)
- `infra/k8s/network-policy/register.yaml`
- `infra/k8s/rbac/roles.yaml`
- `infra/secrets/postgres.enc.yaml` (resolver role; user re-encrypts)
- `infra/argocd/apps/root.yaml`, `infra/argocd/projects/app.yaml`
- `docs/TODO.md`, `docs/START-HERE.md`, tutorial paths per WSS-D-6

Sibling repository `register`, named once per stage. Stage A: `register/docs/dev/plans/PLAN-DWI-DEDICATED-WORKSPACE-INSTANCE.md`, which covers the server's dedicated tenancy, the `pool` table migration and the bootstrap shape; the resolver's source and its hash test vector, whose repository is an open question in that plan's §9; `IRMIN_URL` already per pod. Stage B: none, because the image is unchanged under Kata. The optional OCaml migration after stage B is register's to plan if it is taken up. Each is a plan under register's own gate and is listed in `register/docs/dev/TODO.md` by phase A0.

## 9. Terminology impact

`register/docs/user/TERMINOLOGY.md`: "workspace" is unchanged in meaning. Part 9 of that glossary, written 2026-11-13, defines key resolution, routing, request handling, resolver and router as concepts, and states that one server process does all three jobs today. The resolver of §2 and §3.3 is a resolver in that sense, and Envoy Gateway is the router. No entry exists for the controller or the pool. This plan uses the descriptive names of §2 for those and does not propose glossary entries until stage A lands. `docs/GITOPS-OPERATIONS.md` glossary gains rows for "Resolver", "Workspace controller", "Pool" in phase A6.

## 10. Discussion record, 2026-11-13

This section records what the user stated and the direction the discussion reached. None of it is a ruling. Each item names what it bears on. The register side of the same record is §13 of the counterpart plan.

**Docker Compose stays outside this plan.** The user stated that register's compose setup is for checking the UI and running integration tests against the packaged images, and that it is not meant to be production equivalent. It gets no per-workspace networks, no pairs and no gateway. Nothing in this plan is rendered for compose.

**Three jobs, and who does each here.** The glossary's Part 9 names key resolution, routing and request handling. In stage A the resolver does key resolution, Envoy Gateway does routing, and one register server process per workspace does request handling. On compose one server process does all three, and its in-process routing does not start in the cluster. The user called this "heading in the right direction". WSS-D-1 and WSS-D-2 are untouched by it.

**WSS-D-15 concerns the cluster only.** Compose cannot start a pair in response to a request, and neither plan asks it to. Whether a pair is started on creation or taken from a pool is decided for Kubernetes alone.

**A Kubernetes development environment is a prerequisite.** The routing of §3.1, the objects of §3.2 and a server limited to one workspace are run by no test under compose. The user stated that the current k3d cluster is under development and that the infra plan's first step tears it down. Stage A can be verified only once a cluster exists again. Checks W-1 to W-5 and the unverified premises of WSS-D-13 and WSS-D-15 all need it.

**The OCaml port is in doubt.** The user stated: "I am not sure about the future of an ocaml port. it is unlcear how much of the benefit it would be to have the implementation in ocaml on a unix binary. with or without eio but with parallelism". The user then ruled the track, recorded in §1 and §5.0: Kata under the separated Scala containers, and an optional OCaml migration afterwards in the order multicore Linux binary, Unikraft, unikernel with several cores.
