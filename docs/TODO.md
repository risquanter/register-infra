# Outstanding Tasks — register-infra

> Canonical task list. All pending work is tracked here.
> Uses terminology from AUTHORIZATION-PLAN.md (L0/L1/L2 layers, Phase K).
>
> **Responsibility boundary**: this repo covers infrastructure (Helm charts,
> Istio manifests, OPA policies, NetworkPolicies, SOPS secrets, ArgoCD apps).
> Application-side authorization code lives in `register` and is tracked by
> `docs/prompt-l2-agent.md` in that repo.
>
> **Cross-repo design decisions resolved 2026-07-04 (updated 2026-07-05):**
> - SpiceDB TLS: HTTP in-cluster — mesh (HBONE mTLS) provides encryption.
>   ~~Register app must change `SpiceDbConfig.url` type from `SecureUrl` → `SafeUrl`~~
>   → **RESOLVED**: Wave 0C shipped `MeshServiceUrl` (accepts `http://` and `https://`;
>   mesh mTLS assumed) in `SpiceDbConfig.scala`. No app-side change pending.
>   Revisit for Hetzner (Phase 4) with a real PKI. See ADR-INFRA-010, IMPL-PLAN §C.
> - PostgreSQL SpiceDB DB provisioning: idempotent PostSync Job on the `postgresql` ArgoCD app.
>   Works on fresh and existing clusters. See Pre-SpiceDB §3 below.
>
> **Register app wave status (re-verified against CODE 2026-07-06 — all app-side blockers cleared):**
> - Waves 0B, 0C, 0D, 1, 2, 4–5, 6 ✅ — confirmed in code.
> - **Wave 3 ✅ implemented**: `auth/AuthorizationServiceSpiceDB.scala`, wired in fine-grained
>   mode (`Application.scala` `chooseAuthorizationService`), OTel `authz.check.total` /
>   `authz.check.latency_ms` emitted, T-U1–T-U14 unit tests present.
> - **`register.spicedb` config block ✅ landed** in `application.conf` (commit `1219827`,
>   2026-07-05): `url = ${?SPICEDB_URL}`, `token = ${?SPICEDB_TOKEN}`,
>   `consistency = ${?SPICEDB_CONSISTENCY}`, `timeoutSeconds = ${?SPICEDB_TIMEOUT_SECONDS}`.
>   No in-file defaults for url/token — fine-grained mode fails closed at startup if unset.
>   **These are now the confirmed env var names for Step 2 §register-helm-values below —
>   no longer a proposal.**
> - **`BootstrapProvisionerSpiceDB` ✅ implemented and wired** (commit `1219827`) — writes
>   `owner_user`/`owner_team` tuples via `WriteRelationships` (`OPERATION_TOUCH`) in
>   fine-grained mode. Unblocks BATS §BOOT once the image is deployed.
> - **server-it T-S1–T-S10 ✅ implemented** (commit `d226d17`, 2026-07-06) — `spicedb` service
>   added to `docker-compose.server-it.yml`, `AuthorizationServiceSpiceDBItSpec` covers all 10 cases.
> - **No app-side code blockers remain.** The only outstanding dependency for the L2 path is
>   operational: **a register image built from current `main` deployed to the cluster.**
>   AUTH-PHASES.md was re-checked and has itself been refreshed to match (as of `85ebbd9`).

---

## Completed

### Phase K — Infrastructure Foundation

- [x] K.1 Local K8s bootstrap (k3d + k3s)
- [x] K.2 Container registry (GHCR + k3d image import)
- [x] K.3 PostgreSQL (Helm chart, SOPS secret, ArgoCD app)
- [x] K.4 Keycloak (Helm chart, realm import, SOPS secret, ArgoCD app)
- [x] K.5 Istio ambient (ztunnel, waypoint, PeerAuthentication STRICT)
- [x] K.6 ArgoCD (root app-of-apps, self-heal, projects)

### L0 — Workspace Capability (capability-only mode)

- [x] `REGISTER_AUTH_MODE=capability-only` in register Helm values
- [x] AuthorizationPolicy: public routes `/w/*`, `/workspaces` (exact bootstrap path — corrected 2026-07-09; a `/workspaces/*` prefix rule never matched `POST /workspaces`), `/health`
- [x] OPA `allow.rego`: health + capability routes bypass role checks

### L1 — Identity + Ownership (infra side)

- [x] RequestAuthentication: Keycloak JWT validation, JWKS, audience `register-api`
- [x] AuthorizationPolicy: `requestPrincipals: ["*"]` for protected routes (split into `require-jwt` + `allow-capability-urls`, 2026-07-04)
- [x] EnvoyFilter: strip `x-user-id`, `x-user-email`, `x-user-roles` before JWT validation
- [x] PeerAuthentication: STRICT mTLS per namespace (register, argocd, infra)
- [x] OPA ext_authz: role-based coarse gate, fail-closed, 100ms timeout
- [x] OPA `allow.rego`: viewer write block, admin cache gate, recognized_roles set
- [x] NetworkPolicy: default-deny-all + 15 targeted allow rules (HBONE, waypoint, OPA, DNS, cross-ns)
- [x] CiliumNetworkPolicy: health probe rules (ztunnel SNAT 169.254.7.127/32)
- [x] Kyverno: `inject-seccomp-profile` ClusterPolicy (ADR-INFRA-008)
- [x] Keycloak realm split: dev (`directAccessGrantsEnabled: true`) / prod (`false`)
- [x] Frontend Helm chart + ArgoCD app + NetworkPolicies

### Tests

- [x] 8 bats test suites: header-security, health-probes, mtls-enforcement, network-isolation, opa-authz, pod-security, spicedb, spicedb-provisioning
- [x] 43 OPA unit tests (`tests/opa/allow_test.rego`, 313 lines)
- [x] 8 conftest policies (structural validation of all K8s resource types)
- [x] `run-regression.sh` runner script

### Retired

- [x] ~~waypoint-pss-patch PostSync Job~~ → replaced by Kyverno (ADR-INFRA-008)

---

## L2 Path — Step 0: Pre-SpiceDB Infrastructure Preparation

> **No app-side dependency. Merge anytime.**
> These are additive changes. Completing them before Step 1 reduces that step to
> secret + ArgoCD app only.
>
> Schema blocker resolved: `infra/spicedb/schema.zed` ✅ committed in `register` repo (2026-07-04).
> Per ADR-INFRA-011 and AUTH-PHASES hand-off: register-infra reads this from the `register` checkout.
> Do NOT copy it here.

**§1 — Chart source** ✅
- [x] Official authzed chart (`https://authzed.github.io/helm-charts`) returns HTTP 200 with HTML — no `index.yaml` served, chart does not exist as a usable registry (confirmed 2026-07-05)
- [x] Community chart (`pschichtel/spicedb`) rejected unconditionally — not the primary vendor org (ADR-INFRA-016 §3)
- [x] **Decision: local Helm chart** under `infra/helm/spicedb/` — same pattern as Keycloak, OPA, register, irmin. Container image (`ghcr.io/authzed/spicedb`) is the only external artifact.

**§2 — AppProject extension** ✅
- [x] `batch/Job` added to `infra/argocd/projects/infra.yaml` `namespaceResourceWhitelist` (2026-07-05)

**§3 — PostgreSQL SpiceDB database provisioning** ✅
- [x] DB-init implemented as a **Helm pre-install/pre-upgrade hook** in `infra/helm/spicedb/templates/db-init-job.yaml`
  - Runs before SpiceDB pods start on every `helm upgrade --install`
  - Idempotent SQL: `CREATE DATABASE IF NOT EXISTS`, `CREATE ROLE IF NOT EXISTS`, `GRANT`
  - Reads `postgres-credentials / postgres-password` (superuser) and `spicedb-credentials / db-password` (spicedb_user password)
  - Image: `bitnami/postgresql@sha256:e93732718...` (pre-ADR approved, digest-pinned)
  - Note: `spicedb-credentials` secret must be manually applied before ArgoCD syncs:
    `sops --decrypt infra/secrets/spicedb.enc.yaml | kubectl apply -f -`

**§4 — NetworkPolicy stubs** ✅
- [x] Added to `infra/k8s/network-policy/infra.yaml`: `register→spicedb:8080` ingress, `spicedb→postgresql:5432` egress, kubelet probe CiliumNP on 50051, runner stub (commented, Phase 4)
- [x] Added to `infra/k8s/network-policy/register.yaml`: `register→spicedb:8080` egress (2026-07-05)

---

## L2 Path — Step 1: SpiceDB Running

> **Blocked by**: Step 0 §1 (chart confirmed), Step 0 §3 (DB provisioning Job deployed).
> App-side dependency: none. `register` Wave 3 not needed yet.
> Ref: ADR-INFRA-010, ADR-INFRA-002 (fail-closed availability).

**§secrets** ✅ — created and applied 2026-07-10
- [x] Create `infra/secrets/spicedb.enc.yaml` (SOPS age encryption, same key as `keycloak.enc.yaml`):
  ```yaml
  apiVersion: v1
  kind: Secret
  metadata:
    name: spicedb-credentials   # matches spicedb.credentialsSecretName in values.yaml
    namespace: infra
  stringData:
    preshared-key: "<random ≥32 chars>"
    db-password: "<spicedb_user password — same value as in datastore-uri>"
    datastore-uri: "postgresql://spicedb_user:<password>@postgresql.infra.svc.cluster.local:5432/spicedb"
  ```
  - Generate preshared key: `openssl rand -hex 32`
  - Preshared-key constraint (app side, ADR-022/`SpiceDbToken`): printable ASCII, ≤2048 chars — `openssl rand -hex` output satisfies this
  - `spicedb_user` password must match what the DB-init Job sets (use the same value)
  - Encrypt: `sops --encrypt --age "$(grep 'public key' ~/.config/sops/age/keys.txt | awk '{print $4}')" spicedb-plain.yaml > infra/secrets/spicedb.enc.yaml && rm spicedb-plain.yaml`
  - Applied to cluster 2026-07-10: `sops --decrypt infra/secrets/spicedb.enc.yaml | kubectl apply -f -`

**§local-chart** ✅ — all files created 2026-07-05; migration hook added 2026-07-10
- [x] `infra/helm/spicedb/Chart.yaml`
- [x] `infra/helm/spicedb/values.yaml` (ADR-INFRA-012 T2 approval record, v1.53.0, digest-pinned)
- [x] `infra/helm/spicedb/templates/_helpers.tpl`
- [x] `infra/helm/spicedb/templates/serviceaccount.yaml`
- [x] `infra/helm/spicedb/templates/deployment.yaml`
- [x] `infra/helm/spicedb/templates/service.yaml` (ports 8080 http + 50051 grpc)
- [x] `infra/helm/spicedb/templates/pdb.yaml` (minAvailable: 1, ADR-INFRA-002)
- [x] `infra/helm/spicedb/templates/db-init-job.yaml` (Helm pre-install/pre-upgrade hook; fixed 2026-07-10 — dropped the `serviceAccountName` reference that deadlocked against PreSync hook ordering, and rewrote the `\gexec` SQL to pipe via stdin since `psql -c` doesn't honor it)
- [x] `infra/helm/spicedb/templates/migrate-job.yaml` (**new 2026-07-10** — PreSync hook, `hook-weight: "-3"`, runs `spicedb datastore migrate head` after db-init; SpiceDB pods stayed `NOT_SERVING` without this — db-init only creates the database/role, not SpiceDB's own schema tables)
- [x] `helm lint infra/helm/spicedb` — 0 errors

**§argocd-app** ✅
- [x] `infra/argocd/apps/spicedb.yaml` created — single-source local chart, `project: infra`, `CreateNamespace=false`

**§smoke-test**
- [x] Verify SpiceDB pods healthy: `kubectl -n infra get pods -l app.kubernetes.io/name=spicedb`
  (label set by `_helpers.tpl` in local chart — same convention as all other charts in this repo)
  — confirmed 2026-07-10: both replicas `1/1 Running`, ArgoCD `Health Status: Healthy`, `Sync Status: Synced to HEAD (55a0bf8)`
- [x] Verify PDB: `kubectl -n infra get pdb` — confirmed 2026-07-10: `spicedb` `MIN AVAILABLE 1`, `ALLOWED DISRUPTIONS 1`
- [x] Verify HTTP reachable from register namespace — **passed 2026-07-10**, with three corrections
  to the originally planned command (kept here for the future BATS smoke test):
  - The pod needs a full `restricted`-PSS security context (`runAsNonRoot`, `runAsUser: 100`,
    `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`) —
    bare `kubectl run` is rejected by the namespace's PSS enforcement.
  - The pod needs the label `app.kubernetes.io/name: register` — the spicedb egress/ingress
    NetworkPolicies select source pods by it; unlabeled pods fall into default-deny (curl exit 56).
  - `/v1/schema/read` is a **POST** endpoint (`curl -X POST -H "Content-Type: application/json" -d '{}'`);
    a GET returns `501` gRPC code 12.
  Result on empty datastore: `404` `{"code":5,"message":"no schema has been defined; please call
  WriteSchema to start"}` — this is the pass condition pre-Step-2 (valid key accepted, gateway reached
  through the mesh). A wrong key would return 401/403.
  **Bug found & fixed by this test (2026-07-10)**: cross-namespace ambient traffic travels over HBONE
  port 15008 (not the app port), but `register.yaml`'s egress rules to infra services only allowed the
  app ports → default-deny dropped register→spicedb (and would have hit register→postgres/keycloak
  too). Added port 15008 to all three egress rules + corrected the stale L3 comment
  (`infra/k8s/network-policy/register.yaml`).

---

## L2 Path — Step 2: Schema Applied + App Wired

> **Blocked by**: Step 1 (SpiceDB running).
> **Register app dependency — RESOLVED (re-verified 2026-07-06)**: Wave 3 adapter, the
> `register.spicedb` config block, and `BootstrapProvisionerSpiceDB` are all merged
> (commit `1219827`). No app-side code blocker remains. The only outstanding dependency
> for this step is operational: **a register image built from current `main` deployed**
> to the cluster. `schema.zed` can be applied independently of that.

**§schema** ✅ — applied + verified 2026-07-10
- [x] Applied without `zed` (not installed locally): SpiceDB's HTTP gateway accepts schema
  writes directly, so a port-forward + curl suffices:
  ```bash
  kubectl -n infra port-forward svc/spicedb 18080:8080 &   # 8080 was taken locally
  jq -Rs '{schema: .}' ~/projects/register/infra/spicedb/schema.zed \
    | curl -s -X POST -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
      -d @- http://localhost:18080/v1/schema/write
  # verify: POST /v1/schema/read with -d '{}' returns the full schemaText
  ```
  Read-back confirmed all definitions (user, organization, team, workspace, risk_tree) incl.
  the `admin_workspace` permission.
- [x] ~~Apply via `zed schema write`~~ — original plan below, kept for reference (zed CLI still
  the right tool for the K.6 runner / Phase 4):
  ```bash
  kubectl -n infra port-forward svc/spicedb 8080:8080 &
  zed schema write --endpoint localhost:8080 --token <preshared-key> \
    < /path/to/register/infra/spicedb/schema.zed
  # verify
  zed schema read --endpoint localhost:8080 --token <preshared-key>
  ```
  - Do NOT copy schema.zed here — it must stay in the `register` repo (ADR-INFRA-011)
  - Schema is at `register/infra/spicedb/schema.zed` ✅ (committed 2026-07-04)
  - Note: schema includes `permission admin_workspace = owner_user + owner_team->manage_team`
    (added beyond AUTH-PLAN §L2.1 original — required by Wave 5 rotate/delete; AUTH-PHASES Phase 0)

**§register-helm-values** ✅ — done 2026-07-10 (`SPICEDB_URL`/`SPICEDB_TOKEN` in
`infra/helm/register/values.yaml`; secret created as `infra/secrets/spicedb-register.enc.yaml`,
name `spicedb-preshared-key-register`, key `spicedb-preshared-key`, ns `register` — same token
value as `spicedb-credentials`. ⚠ `SPICEDB_TOKEN`'s secretKeyRef is not `optional`, so apply the
secret before syncing the register app: `sops --decrypt infra/secrets/spicedb-register.enc.yaml | kubectl apply -f -`)
- [x] Add to `infra/helm/register/values.yaml` env block:
  ```yaml
  - name: SPICEDB_URL          # confirmed name — application.conf `spicedb.url = ${?SPICEDB_URL}`
    value: "http://spicedb.infra.svc.cluster.local:8080"   # HTTP in-cluster — mesh encrypts
  - name: SPICEDB_TOKEN        # confirmed name — application.conf `spicedb.token = ${?SPICEDB_TOKEN}`
    valueFrom:
      secretKeyRef:
        name: spicedb-preshared-key-register   # copy of preshared key in register namespace
        key: spicedb-preshared-key
  # optional, both have SpiceDbConfig case-class defaults if unset:
  # - name: SPICEDB_CONSISTENCY       # "minimize-latency" (default) | "fully-consistent"
  # - name: SPICEDB_TIMEOUT_SECONDS   # default 10
  ```
  - The secret `spicedb-preshared-key-register` must exist in the `register` namespace:
    create `infra/secrets/spicedb-register.enc.yaml` with the same token value, namespace: register
  - ~~Register app prerequisite: `SpiceDbConfig.url` must accept `http://`~~ → **RESOLVED**:
    `MeshServiceUrl` accepts http/https (Wave 0C ✅, `SpiceDbConfig.scala`)
  - ⚠ No in-file defaults for url/token — if either env var is unset, fine-grained mode
    fails closed at startup (by design, per `application.conf` comment)

**§auth-mode-switch** *(requires Wave 3 deployed image)*
> Valid modes (IMPL-PLAN): `capability-only`, `identity`, `fine-grained`.
> ⚠ **`identity` mode does NOT consult SpiceDB** — it wires `AuthorizationServiceNoOp`
> (AUTH-PLAN: "Wired when register.auth.mode = capability-only or identity").
> The SpiceDB end-to-end demo requires `fine-grained`. Switch in two stages:
- [ ] Stage 1: `REGISTER_AUTH_MODE` `capability-only` → `identity` in `infra/helm/register/values.yaml`
      (JWT required, any authenticated user with the key allowed; SpiceDB not consulted)
- [x] Stage 1 infra impact (Wave 6, landed 2026-07-05) — **corrected 2026-07-06**: the bootstrap
      endpoint's actual path is `POST /workspaces` (exact, no trailing content — "bootstrap" is
      just its internal name, see `WorkspaceLifecycleEndpoints.scala`), not `/workspaces/bootstrap`.
      A `/workspaces/*` prefix rule never matched that exact path, so it was dead weight in
      `allow-capability-urls` and has been removed (`infra/k8s/istio/authorization-policy.yaml`).
      No move to `require-jwt` was needed: that policy's ALLOW rule has no path restriction, so
      `/workspaces` is already covered whenever a valid JWT is presented, matching Wave 6's intent.
      Still verify OPA `allow.rego` does not treat `/workspaces` as a public capability route
      outside capability-only mode.
- [ ] Stage 2: `REGISTER_AUTH_MODE` `identity` → `fine-grained` (SpiceDB consulted on every check)
- [ ] Verify end-to-end (fine-grained): `curl -H "Authorization: Bearer <keycloak-token>" http://<ingress>/w/<key>/risk-trees` → 200 (OPA allows, SpiceDB allows owner)
- [ ] Verify fail-closed: same request without token → denied. ⚠ AUTH-TESTING-PLAN asserts
      **403** for missing/expired JWT (B-L1-2/3, B-FC-2); Istio commonly returns 401 for
      invalid tokens. Verify actual codes and reconcile with the register team if the
      BATS assertions need amending — do not silently change either side

**§test-personas** *(new 2026-07-08 — precondition for §seed-relationships below)*
> **Insight:** OPA's coarse role gate (`allow.rego` `recognized_roles :=
> {"analyst", "editor", "viewer", "team_admin"}`) is **mode-agnostic** — always
> enforced, regardless of `REGISTER_AUTH_MODE`. This means alice/bob/carol
> (AUTH-TESTING-PLAN's fine-grained personas) need *some* recognized Keycloak
> role each purely to clear OPA before ever reaching SpiceDB — their **SpiceDB
> relationship**, not their Keycloak role, is the actual thing under test.
> This is a *different axis* from the existing `demo-editor`/`demo-analyst`/
> `demo-viewer`/`demo-admin` realm users, which test OPA's Layer 1 role gate
> specifically. No redesign needed — alice/bob/carol are a standard, valid
> ReBAC test-persona set (owner / viewer / no-relation), same convention
> SpiceDB's own docs use. The gap is purely that the accounts don't exist yet.
- [ ] Add 3 users to `infra/helm/keycloak/realms/register-realm-dev.json`: `alice`,
  `bob`, `carol` — each with a baseline recognized role (e.g. `viewer`) sufficient
  to clear the OPA gate. Their SpiceDB relationship (below) is what actually varies.
- [ ] Record each user's Keycloak `sub` (UUID) — required for both SpiceDB
  relationship tuples and the BATS `ALICE_JWT`/`BOB_JWT`/`CAROL_JWT`/`*_SUB` env contract

**§seed-relationships** *(for demo + BATS §L2 — must match AUTH-TESTING-PLAN pre-seeded state)*
- [ ] Seed test tuples via port-forward (user IDs are Keycloak `sub` UUIDs):
  ```bash
  zed relationship create workspace:<ws1Id> owner_user user:<aliceSub>   # alice = owner
  zed relationship create workspace:<ws1Id> viewer     user:<carolSub>   # carol = viewer
  zed relationship create risk_tree:<tree1Id> workspace workspace:<ws1Id> # tree→ws inheritance
  # bob: intentionally NO tuples (negative-case user)
  ```
  (Previous plan seeded `editor`/`viewer` only — corrected to match AUTH-TESTING-PLAN §L2:
  owner_user + viewer + tree-inheritance tuple, three users alice/bob/carol)
- [ ] End-to-end curl demo: Keycloak token (owner) → Istio headers → OPA gate (pass) → app → SpiceDB `check(ViewWorkspace/DesignWrite, workspace)` → allow

---

## L2 Path — Step 3: Provisioning Job + CI (K.6)

> **Blocked by**: Step 1 (SpiceDB running).
> These are independent of Wave 3 and can be done in parallel with Step 2.
> Ref: AUTH-PLAN §K.6, AUTH-PHASES Phase 3, **IMPL-PLAN §K.6 Amendment (bidirectional reconcile)**.

- [x] K.6 authorization graph provisioning job — **implemented + verified live 2026-07-15**:
  `scripts/spicedb-provision.sh` (env-driven core, reused verbatim by future CI) +
  `scripts/spicedb-provision-local.sh` (dev launcher: temp port-forward + key from
  cluster secret, never echoed) + `infra/spicedb/relationships.yaml` (git-authoritative
  config, currently empty) + `tests/bats/spicedb-provisioning.bats` (11 tests, all green
  live: flatten validation, idempotence, orphan WARN+delete+strict exit 1, B-K6-4 owner
  survival). Semantics note: the job *always* reconciles (deletes orphans);
  `STRICT_DRIFT=true` (default) additionally fails the run so a pipeline goes red.
  Scope enforcement is structural: owner relations are inexpressible in the config
  (unknown-key rejection) and invisible to the read filter. New dev prerequisite:
  mikefarah `yq` ≥ 4 (YAML→JSON; checksum-verified install). Original spec:
  idempotent write of org/team→workspace relationships sourced from a config file
  in git, with **full bidirectional reconcile** (IMPL-PLAN §K.6 Amendment):
  - `to_write = intended − actual`; `to_delete = actual − intended` (orphans = privilege creep)
  - On drift: log each orphaned tuple at WARN with full detail; fail pipeline when
    `strict-drift = true` (default), warn-and-continue otherwise
  - **Scope: team/org relations only** (`editor`, `analyst`, `viewer`, `team_admin`, `org_member`).
    **Never manage `owner_user`/`owner_team`** — those are app-lifecycle-written (Wave 6);
    BATS B-K6-4 asserts the job leaves them untouched
  *For now: manual port-forward invocation. Verified 2026-07-08: `.github/workflows/` only has
  Terraform CI (unrelated); the register app repo has no CI at all; a GitHub-hosted runner has
  no network path to a local k3d cluster regardless. So "wire to CI" is not a dependency gap —
  it correctly comes after the Phase 4 ARC self-hosted runner exists, not before.*
  - [x] **Design session (guided)** — held 2026-07-15, decisions:
    1. **Tooling: bash + curl + jq** against the HTTP gateway (`/v1/relationships/read` +
       `/v1/relationships/write`) — the channel already proven by the schema write and the
       BATS probe; no `zed`/gRPC dependency. Follow-up recorded: this opens simplifying the
       Phase 4 runner path (ADR-INFRA-011 §3) to HTTP-only, potentially retiring :50051.
    2. **Config: hierarchical YAML in register-infra** (`infra/spicedb/relationships.yaml`):
       orgs → members / teams (admins, members) → workspace grants, plus a `users:`
       name→Keycloak-sub map; the job flattens it to tuples before diffing.
    3. **Source of truth: the git file is authoritative**; humans edit by PR, orphaned
       tuples in SpiceDB are drift. Keycloak stays authentication-only.
    4. **Invocation: one environment-driven core script, reused verbatim by CI later.**
       The script takes only `SPICEDB_URL` + key (env); a thin local launcher provides
       them for dev (temporary port-forward + key read from the cluster secret, never
       echoed) and the Phase 4 in-cluster runner provides them natively (Service DNS +
       mounted secret) and runs the identical script. CI-parity lives at the script
       level, not the execution level.
- [x] K.6 app service-account write scoping — **decision made 2026-07-06: defer (Option A)**.
  SpiceDB (OSS) has no mechanism to scope a preshared key to specific relations — the
  `owner_user`/`owner_team`-only write restriction in IMPL-PLAN's L2.0 exit criterion is
  enforced today only at the Scala type level (`BootstrapProvisioner` env-narrowing), not by
  SpiceDB itself. For the current phase (local-dev, single operator, no untrusted tenants) a
  single shared preshared key stays as-is; real enforcement is deferred to the Hetzner
  planning item below (Option C). See that item for the full A/B/C option analysis.
- [ ] K.6 CI/CD deployment workflow — **corrected 2026-07-08**: cannot be real CI/CD against
  `local-dev` (GitHub-hosted runners have no network path to a local k3d cluster). Split:
  - [ ] Now: a manually-invoked `helm upgrade --install` + smoke-check script (same shape as
    the provisioning job above), including the header-spoofing gate (B-K5-1–3 — IMPL-PLAN
    K.6 checklist: "header spoofing test is gated in K.6 CI post-deploy step")
  - [ ] Real CI/CD (build+test on every push, deploy-on-merge): lands against **Hetzner**
    once it's reachable — GitHub-hosted runners *can* reach a public Hetzner IP, so this is
    achievable there without waiting for the ARC self-hosted runner. See Phase 4a.

---

## L2 Path — Step 4: BATS Verification

> **Blocked by**: Step 2 fully live. ⚠ §L2/§L2W/§FC require auth mode = **`fine-grained`**
> (not `identity` — see Step 2 §auth-mode-switch) + Wave 3 deployed.
> Wave 6 ✅ landed app-side 2026-07-05 — §BOOT needs the Wave 6 **image deployed**, no longer code.
> Register-side gate: T-U1–T-U7 (Wave 3 mock-adapter unit tests) must pass before §L2/§FC run
> (AUTH-TESTING-PLAN §W3).
> Env var contract for all suites (REGISTER_URL, ALICE_JWT, BOB_JWT, CAROL_JWT, WS1_KEY, WS1_ID,
> TREE1_ID, SPICEDB_URL, SPICEDB_TOKEN + EXPIRED_JWT, WRONG_REALM_JWT for §L1): AUTH-TESTING-PLAN §Prerequisites.
> Ref: AUTH-PHASES Phase 3–4, AUTH-TESTING-PLAN.

- [ ] BATS §L0 (B-L0-1–3): capability-only mode — likely already covered by existing bats suites; verify against AUTH-TESTING-PLAN §L0 test IDs
- [ ] BATS §K5 (B-K5-1–3): header spoofing — likely covered by `header-security.bats`; verify against AUTH-TESTING-PLAN §K5
- [ ] BATS §L1 (B-L1-1–4): identity mode — requires `REGISTER_AUTH_MODE=identity` + Wave 2 image deployed; needs `EXPIRED_JWT` + `WRONG_REALM_JWT` fixtures (second throwaway realm or saved expired token)
- [ ] BATS §L2 / §L2W: fine-grained read/write — requires `fine-grained` mode + Wave 3 deployed + schema applied + seed tuples (owner_user/viewer/tree — Step 2 §seed-relationships)
- [ ] BATS §FC (B-FC-1–3): fail-closed behaviour — requires Wave 3 deployed; SpiceDB unavailable → **403, not 503** (block via NetworkPolicy or scale down during test); B-FC-3 additionally asserts the anonymous sentinel UUID `00000000-…-000000000000` has zero tuples
- [ ] BATS §BOOT (B-BOOT-1–3): bootstrap ownership lifecycle — app-side blocker cleared: `BootstrapProvisionerSpiceDB` is implemented and wired in fine-grained mode (commit `1219827`), writing `owner_user`/`owner_team` tuples via `WriteRelationships`. Only remaining dependency is the image deploy (Step 2)
- [ ] BATS §K6 (B-K6-1–4): drift detection — requires K.6 provisioning job ✅ (landed 2026-07-15) + Wave 3 deployed; B-K6-4 asserts ownership tuples survive a provisioning run — infra-level equivalent already green (`spicedb-provisioning.bats` 2.4 writes an `owner_user` canary via the API and proves it survives + is invisible to the diff); re-verify against app-written tuples once Wave 3 bootstrap runs
- [ ] All suites pass → authorization-complete gate for any non-dev environment (AUTH-TESTING-PLAN §Completion Criteria)

> ⚠ **BATS passing ≠ L2 usable.** The suites above run via `kubectl port-forward`
> with pre-obtained JWTs (the `REGISTER_URL`/`ALICE_JWT` env contract). They
> exercise the auth *logic* but bypass real external exposure. See Step 5.

---

## L2 Path — Step 5: Usable Exposure (L2 completion blocker)

> The L2 fine-grained rollout **cannot be considered complete** until the
> functionality it gates is actually reachable and usable by a real client —
> not just via port-forward. A user must be able to authenticate and exercise
> every L2 auth feature end-to-end through the front door.

- [x] **Ingress live over HTTPS (local) — DONE + verified from a clean bootstrap (2026-07-08).**
  `register-ingress` Gateway terminates HTTPS on 443; cert-manager self-signed
  `ClusterIssuer` (`infra/k8s/cert-manager/selfsigned-issuer.yaml`) issues the
  `register-ingress-tls` cert; the `world→gateway:443` CiliumNetworkPolicy
  (`network-policy/register.yaml`) admits external traffic; everything else stays
  default-deny. All GitOps-deployed (mesh-policy). Verified: `curl -k https://localhost:8443/`
  → `200` serving the frontend SPA. No plaintext :80. Hetzner still needs the ACME issuer
  (see "Production certificate scheme" below) — that's the only remaining piece of this item.
  Foundation re-verified in the same rebuild: keycloak DB, kyverno, ArgoCD-ambient all green;
  the `register` app deployed from `local/register-server:dev` (⚠ confirm this is built from
  current `main` before trusting L2 behavior — see the operational note at the top of this file).
- [ ] **Production certificate scheme — decided 2026-07-08, execute as Phase 4b** (after
  Phase 4a bare-IP rollout, see Phase 4 below). Domain: **risquanter.com** (already owned,
  registered at a local provider that operates via **support tickets** — DNS changes are
  manual/slow, not self-service or API-driven). Hostname: **register.risquanter.com**.
  DNS stays at the registrar (simplest, no reason to delegate elsewhere).
  - **HTTP-01, not DNS-01** — chosen specifically because of the support-ticket DNS friction:
    HTTP-01 needs the A record set **once** (one support ticket), then Let's Encrypt's
    automatic challenge/renewal needs no further DNS involvement ever. DNS-01 would need a
    TXT record change (another support ticket) on every renewal cycle — operationally bad
    fit here. Revisit only if a wildcard cert is ever needed.
  - Replace the self-signed issuer with a cert-manager **ACME `ClusterIssuer` (Let's
    Encrypt)** — free, no cost, standard cert-manager production pattern. The Gateway,
    `Certificate`, HTTPRoute, and NetworkPolicy do **not** change; only the issuer swaps
    (see the Multi-Environment Values Overlay item — the issuer is the env-specific piece).
  - [ ] Submit support ticket: A record `register.risquanter.com` → Hetzner server's public IP
  - [ ] Swap `infra/k8s/cert-manager/` `ClusterIssuer` from `selfsigned-local` to an ACME
    issuer (HTTP-01 solver via the existing ingress Gateway)
  - [ ] Verify: `curl https://register.risquanter.com/` gets a browser-trusted cert, no `-k` needed
  - Optionally add an HTTP→HTTPS 301-redirect listener for browser UX.
- [ ] **Keycloak externally reachable** — a browser/client can reach Keycloak to
  complete the OIDC login and obtain a JWT (today Keycloak is internal-only).
  Requires an ingress route to Keycloak + `KC_HOSTNAME_STRICT`/hostname pinned.
  Hostname not yet decided (e.g. a subdomain under risquanter.com) — follows the same
  bare-IP-first (Phase 4a) → real-hostname (Phase 4b) split as the register app once chosen.
- [ ] **Real end-to-end round-trip** (not port-forward, not a hand-minted token):
  browser → Keycloak login → JWT → `https://<host>/w/<key>/…` → OPA gate →
  SpiceDB fine-grained check → allowed/denied as the schema dictates.
- [ ] Only when the above hold is the L2 path **usable**, not merely test-green.

---

## Open — Phase 3: Hardening (independent of L2 path)

- [x] register↔irmin startup-ordering resilience — **app-side fix landed** (register repo,
  2026-07-09): `StartupReadiness.awaitReady` gate — jittered exponential backoff capped at
  5s, bounded by `IRMIN_HEALTHCHECK_BUDGET` (total elapsed budget, default 45s in-app),
  fail-closed after the budget. See register's ADR-031 (startup readiness vs request-path
  resilience) and NOTES.md. `infra/helm/register/values.yaml` now sets
  `IRMIN_HEALTHCHECK_BUDGET=90s` — a conservative initial estimate (2x the app default) for
  full fresh-cluster bootstrap, not yet empirically measured against this cluster.
  - [ ] **[next teardown cycle]** Verify on a real rebuild: register should retry and
    recover instead of crash-looping while mesh-policy/irmin converge. If the crash-loop is
    gone but takes noticeably long, or if it still crash-loops (budget too short), tune
    `IRMIN_HEALTHCHECK_BUDGET` accordingly and record the observed reconcile time here.
- [x] Automated SpiceDB bats test (regression coverage for HTTP reachability + schema load) — landed 2026-07-15 as `tests/bats/spicedb.bats` (10 tests, all green on first run): structural health (pods/PDB/Service ports), register-side wiring (secret + `SPICEDB_URL`/`SPICEDB_TOKEN` env), live mesh probe from a register-labeled restricted-PSS pod (POST `/v1/schema/read`, key via `secretKeyRef` — never materialized in the runner), schema read-back (all 5 definitions), and wrong-key rejection (401/403). Picked up automatically by `run-regression.sh` Phase 4.
- [x] Retire the last PERMISSIVE exception — done 2026-07-15: SpiceDB kubelet probes switched to `httpGet /healthz` on the gateway :8080 (endpoint verified live: `200 {"status":"SERVING"}`, unauthenticated), `spicedb-grpc-probe-permissive` deleted from `peer-authentication.yaml`, CiliumNP renamed `allow-ingress-spicedb-grpc-healthcheck` → `allow-ingress-spicedb-healthcheck` (port 50051 → 8080), `network-isolation.bats` 4.7/4.8 updated in lockstep. **No port-level PERMISSIVE exception remains.** Both apps auto-sync with `prune: true`, so the old PA and CiliumNP are removed automatically. Ideal order is spicedb (new HTTP probes, which also work while PERMISSIVE still exists) before mesh-policy (PA deletion); if mesh-policy happens to sync first, old pods' plaintext gRPC probes fail under STRICT for the short window until the spicedb rollout replaces them — transient, and harmless while the app is still capability-only.
- [ ] Promote PeerAuthentication to mesh-wide STRICT in `istio-system` (currently per-namespace)
- [ ] ResourceQuota per namespace (complement LimitRange with hard caps on CPU/memory/pod count)
- [ ] PSS: upgrade `infra` namespace from baseline enforce → restricted enforce

---

## ✅ DECIDED — Multi-Environment Values Overlay (ADR-INFRA-014; implement before Phase 4b)

> **Status: decided 2026-07-08. Helm value overlays (image.repository + Keycloak realm)
> implemented; the raw-manifest `infra/k8s/` split and the per-cluster ArgoCD instances are
> still pending.** Full reasoning and rejected alternatives in
> [ADR-INFRA-014](adr/ADR-INFRA-014.md). Surfaced 2026-07-06 while investigating the
> `register-server` image-tag drift bug — not part of the original AUTH-PLAN/Phase rollout.

**The problem:** a Helm chart with environment-specific values held in a single `values.yaml`,
hand-edited in place per target environment, drifts silently — nothing forces the "flip this
value when you change environments" step, which is the anti-pattern that produced the earlier
`register-server` image-tag drift. The image-repo axis (`image.repository` local-registry ↔
GHCR) is its own overlay pair `values-localreg.yaml`/`values-ghcr.yaml` on the home-built
charts, **decoupled from the cluster** (ADR-INFRA-014 amendment 2026-08-21); the Keycloak
realm (dev ↔ prod) is a separate cluster overlay `values-local.yaml`/`values-hetzner.yaml`.
The remaining env-coupled value with no overlay yet is the cert-manager
ClusterIssuer — self-signed for local vs ACME for Hetzner — which lives in the shared
`infra/k8s/` path and needs the raw-manifest split below.

**The candidate fix:** split each affected chart's values into a shared base (`values.yaml`)
plus one overlay file per environment (`values-local.yaml`, `values-hetzner.yaml`), with a
separate ArgoCD `Application` per environment/destination layering
`valueFiles: [values.yaml, values-<env>.yaml]`. This generalizes the pattern the repo already
half-uses for Keycloak's realm split, minus the manual-flip failure mode.

**Concrete case that needs this — the TLS ClusterIssuer (added 2026-07-08):**
`infra/k8s/cert-manager/selfsigned-issuer.yaml` is a **self-signed** `ClusterIssuer` for local
dev, but it lives in the shared `infra/k8s/` path that the `mesh-policy` Application syncs to
**every** environment. On Hetzner that would wrongly apply the self-signed issuer instead of the
ACME/Let's Encrypt one (see Step 5 "Production certificate scheme"). The issuer is the only
env-specific piece of the ingress (Gateway/HTTPRoute/Certificate/NetworkPolicy are all shared),
so it is the minimal, concrete driver for this overlay decision: some `infra/k8s/` resources must
be selectable per environment. Until resolved, Hetzner must not blindly sync the self-signed issuer.

> **Timing clarified 2026-07-08**: Phase 4a (Hetzner, bare IP) can reuse the *same*
> self-signed issuer as local — no collision yet, since neither environment needs ACME.
> The collision only becomes real at the **4a→4b transition**, when Hetzner needs ACME
> while local still needs self-signed. This decision must land before Phase 4b (the
> DNS/cert step), not before Phase 4a — narrows the "before vs. as part of Phase 4"
> question below to specifically "before Phase 4b."

**Decided (ADR-INFRA-014):**
- [x] Resource-selectability mechanism: **Option A — directory split** (`infra/k8s/shared/` +
  `infra/k8s/local/` + `infra/k8s/hetzner/`), not Kustomize, not an ad-hoc carve-out. Mirrors
  the same "shared base + per-env overlay" model chosen for Helm charts — one consistent
  pattern repo-wide instead of a different answer per file type.
- [x] Scope: `register`, `keycloak`, `frontend`, `irmin` charts (surveyed all 7 charts;
  these 4 have real environment-coupled values today — image provenance/pull policy,
  hostname, realm file). `opa` and `spicedb` pull digest-pinned registry images identically
  in both environments and need no overlay (SpiceDB will need one later for its TLS URL
  scheme once Hetzner gets real PKI — tracked in Phase 4a).
- [x] **Two independent ArgoCD instances**, one per cluster, neither registered as a remote
  cluster in the other — no live credential ever crosses the boundary (mirrors ADR-INFRA-011's
  rejection of exported kubeconfigs for CI). Every `Application.spec.destination.server` stays
  `https://kubernetes.default.svc` in both. Consequence: `mesh-policy` becomes two Applications
  (one per cluster's ArgoCD instance), each syncing `infra/k8s/shared` + its own `infra/k8s/<env>`.

**Implementation checklist (not started):**
- [ ] Split `infra/k8s/` into `shared/` (11 of today's 12 files) + `local/cert-manager/` +
  `hetzner/cert-manager/` (per ADR-INFRA-014 §3)
- [x] Convert the charts to `values.yaml` + overlays. Home-built charts (`register`,
  `frontend`, `irmin`) use the **image-repo** overlay `values-localreg.yaml` /
  `values-ghcr.yaml` (`image.repository` local-registry ↔ GHCR, plus `ghcr-pull`), decoupled
  from the cluster (ADR-INFRA-014 amendment). `keycloak` uses the **cluster** overlay
  `values-local.yaml` / `values-hetzner.yaml` (realm dev ↔ prod). The shared `values.yaml`
  keeps `image.tag`/`pullPolicy`. Still to fold into a cluster overlay: register's ingress
  host and the cert issuer (self-signed ↔ ACME) once settled (Phase 4b)
- [ ] Bootstrap Hetzner's own ArgoCD instance (Phase 4a) — see "Bootstrap doc restructure"
  housekeeping item for the shared platform-bootstrap doc this should follow
- [ ] Update `infra/argocd/apps/mesh-policy.yaml` to multi-source (`infra/k8s/shared` +
  `infra/k8s/local`) on the local instance; create the Hetzner-instance equivalent pointing
  at `infra/k8s/shared` + `infra/k8s/hetzner` when Phase 4a starts

---

## ✅ DECIDED — SpiceDB Write-Scoping Enforcement (ADR-INFRA-015; implement before Phase 4b)

> **Status: decided 2026-07-08, not yet implemented.** Full reasoning and rejected
> alternatives in [ADR-INFRA-015](adr/ADR-INFRA-015.md). Surfaced 2026-07-06 while
> reviewing the K.6 app service-account scoping requirement.

**The problem:** SpiceDB (OSS/self-hosted) has no mechanism to scope a preshared key to a
subset of relations or operations — a valid key grants full read/write access to the entire
API. This conflicts with IMPL-PLAN's L2.0 exit criterion, which calls for the register app's
credential to write **only** `owner_user`/`owner_team` on `workspace`, and the K.6
provisioning job's credential to write everything *except* those two relations (BATS
B-K6-4). Neither restriction is enforceable by SpiceDB itself today; the only real boundary
is Scala-level (`BootstrapProvisioner` env-narrowing in the app), which doesn't survive a
compromised process holding the shared token.

**Options considered (2026-07-06 analysis):**
- **A — Defer (chosen for now):** keep the single shared preshared key. Zero engineering
  cost; matches ADR-INFRA-010; acceptable while this is local-dev, single-operator, no
  untrusted tenants. Accepted risk: a compromised register-server or runner pod can write
  arbitrary SpiceDB relations, not just the ones it's supposed to.
- **B — Multiple preshared keys** (one for the app, one for the CI/runner): cheap
  (one more SOPS secret + Helm value), but provides isolation-of-exposure on leak, **not**
  actual least-privilege — both keys remain equally privileged over the whole API. Do not
  present this as satisfying the exit criterion if it's ever implemented.
- **C — Enforcement gateway (candidate for Hetzner):** an OPA/Envoy ext_authz gate fronting
  SpiceDB's service, keyed to mesh workload identity (SPIFFE, not a bearer token), inspecting
  `WriteRelationships` payloads against an allow-list per caller identity. This is the only
  option that provides real least-privilege, and reuses the K.5 OPA-ext_authz pattern this
  repo already has for the register API. Real cost: a new waypoint, a new OPA policy +
  its own test suite, latency on every SpiceDB write, and an ongoing obligation to keep the
  allow-list in lockstep with `schema.zed`.

**Decided (ADR-INFRA-015): B + C.** Separate preshared keys per calling component
(register-server vs. the K.6 runner) *and* an OPA/Envoy ext_authz gateway fronting
SpiceDB, enforcing a per-workload-identity relation-type allowlist on writes. Reasoning:
the product's three trust layers (public/Layer 0, small-team/Layer 1, enterprise/Layer 2)
share one SpiceDB backend on Hetzner — a compromise of the Layer-0-facing app must not
reach Layer-2 org/team relations. Known, accepted residual gap: this scopes *which
relation types* a caller may write, not *which specific resource instances* — a full RCE
compromise of register-server can still forge `owner_user` on an arbitrary workspace
(any workspace, not just its own). Closing that further was evaluated and rejected (see
ADR-INFRA-015 "Alternatives Rejected" — it would require re-implementing
`BootstrapProvisioner`'s own correctness logic a second time in Rego). B+C substantially
reduces blast radius from "full authorization-graph takeover" to "workspace-ownership
forgery + broad read access" — it does not reduce it to zero, and is not a substitute
for hardening register-server against compromise in the first place.

**Implementation checklist (not started):**
- [ ] Create `infra/secrets/spicedb-register.enc.yaml` and `runner-spicedb-token.enc.yaml`
  (the latter's path already planned in ADR-INFRA-011 §4) — separate preshared keys
- [ ] Update `infra/helm/spicedb/values.yaml`/`spicedb.enc.yaml` to a comma-joined
  `preshared-key` covering both callers
- [ ] Deploy a waypoint for the `infra` namespace (does not exist yet — only `register` has one)
- [ ] Build `infra/k8s/opa/spicedb-write-gate.yaml` (EnvoyFilter) + `spicedb_write_gate.rego`
  (per-identity relation allowlist) + its unit test suite
- [ ] Resolve the HTTP-vs-gRPC body-inspection question (register-server calls SpiceDB over
  HTTP/8080, the runner over gRPC/50051 per ADR-INFRA-011 §3 — flagged as an open
  implementation detail in ADR-INFRA-015, not yet solved)
- [ ] If this is ever deferred again in practice, reword the IMPL-PLAN L2.0 exit criterion
  (register repo) to stop claiming credential-level scoping that doesn't exist

---

## Open — Phase 4: Hetzner Migration (K.7)

> **Gate — decided 2026-07-08: Phase 4 does not start until L2 Path Steps 1–4 are
> complete and verified locally** (Step 5 "Usable Exposure" passing against the local
> cluster). Provisioning real paid infrastructure before local fine-grained auth actually
> works would mean debugging L2 issues on Hetzner instead of localhost — strictly worse.
>
> **Sequencing — decided 2026-07-08**: two sub-phases. **4a** stands up Hetzner reachable
> by bare IP only, with the **full GitOps aim from day one** (not a shortcut skipped because
> it's IP-only) — this is where nearly everything below lives. **4b** is the short,
> DNS/certificate-only follow-up once a domain is pointed at it (see Step 5 "Production
> certificate scheme" for the concrete plan — domain, hostname, and DNS approach are
> already decided). Domain (risquanter.com) is already owned; nothing about 4a depends on it.

### Phase 4a — Hetzner, bare IP, full GitOps

> **Note**: K.6 ARC runner (schema apply automation) is part of this phase.
> Until ARC is live, schema apply is manual port-forward (Step 2 §schema above).
>
> Real CI/CD (build+test on push, deploy on merge) becomes achievable here — unlike
> local-dev, GitHub-hosted runners *can* reach a public Hetzner IP. See Step 3's K.6
> CI/CD item.

- [ ] Istio Gateway + HTTPRoute + **self-signed** `ClusterIssuer` reachable via the
  server's bare public IP — same pattern already built and verified for local dev
  (`infra/k8s/istio/ingress-gateway.yaml`, `selfsigned-issuer.yaml`). No domain needed yet.
- [ ] `KC_HOSTNAME_STRICT=true` — can pin to the bare IP initially; revisit once Keycloak's
  own external hostname is decided (Step 5 "Keycloak externally reachable")
- [ ] Terraform remote state (S3-compatible backend for multi-operator / CI access)
- [ ] Keycloak realm switch (`realmFile: realms/register-realm-prod.json` in Keycloak Helm values)
- [ ] SpiceDB TLS: switch from HTTP to HTTPS with cert-manager cert + JVM trust injection once a
  real PKI exists (ADR-INFRA-010). App side needs no type change — `MeshServiceUrl` already
  accepts https; for internet-facing (non-mesh) endpoints the app would use `SecureUrl` instead
- [ ] ARC controller + runner namespace (CI automation for SpiceDB schema lifecycle, ADR-INFRA-011).
  **Not the same thing as the YubiKey below** — the YubiKey secures git commit signing / SOPS
  decryption (who you are), it does not give a workflow network access to the cluster (what a
  runner needs). ARC solves reachability by living *inside* the cluster; no kubeconfig ever
  leaves it (ADR-INFRA-011's explicit reasoning for rejecting the "export kubeconfig to GH
  Secrets" alternative).
- [ ] Runner NetworkPolicy (scoped egress to `spicedb:50051` for `zed` CLI gRPC)
- [x] ~~YubiKey dual-recipient SOPS~~ **superseded 2026-08-17** — pulled forward and
  redefined. The model is now **two-recipient** (primary YubiKey + **offline backup** age
  key), applied **manually** (`sops -d | kubectl apply`); there is no software cluster key
  and no ArgoCD SOPS plugin. Docs done (`SECRETS-BOOTSTRAP.md`, `SOPS-YUBIKEY-MODEL.md`
  rewritten). **Remaining operational steps are hardware-bound** and tracked in the
  cluster-bring-up checklist (not this file): harden PIV PIN/PUK, install
  `age-plugin-yubikey`, generate the on-chip identity + offline backup, write the real
  two-recipient `.sops.yaml`, and recreate the four secrets under both recipients (the four
  dead `*.enc.yaml` encrypted to the lost key were deleted).

### Phase 4b — DNS + real certificate (see Step 5 for the full plan)

- [ ] Submit support ticket: A record `register.risquanter.com` → Hetzner public IP
- [ ] Swap `ClusterIssuer` from self-signed to ACME/Let's Encrypt (HTTP-01) — requires the
  Multi-Environment Values Overlay decision above (self-signed for local, ACME for Hetzner)
- [ ] Verify browser-trusted HTTPS, no `-k`/cert warnings

---

## Deferred — Blocked on App-Side Changes

- [ ] **Wire the PostgreSQL-backed workspace store into the register chart** (workspace-metadata persistence) — **UNBLOCKED 2026-07-05**, **still open 2026-07-12**.

  **Why it matters / what's wrong today.** The register Helm chart
  (`infra/helm/register/values.yaml`) sets `REGISTER_REPOSITORY_TYPE=irmin`, so
  *risk trees* persist to Irmin — but it leaves the *workspace store* on its
  in-memory default (`TrieMap`). The chart's own comment (the `env:` preamble)
  says as much: "in-memory for workspace metadata (TrieMap). When
  WorkspaceStorePostgres is implemented … add DB_* env vars here." Result on the
  cluster: a pod restart (rollout, node drain, OOM) silently drops every
  workspace even though its trees survive in Irmin — the capability URL points
  at a workspace that no longer exists. This is the **K8s twin of register-repo
  `docs/dev/TODO.md` item 10**, which was fixed for docker-compose on 2026-07-12
  (`.env.irmin` now sets `REGISTER_WORKSPACE_STORE_BACKEND=postgres`). The two
  deployment paths are independent; the compose fix does nothing for the cluster.

  **App side is ready (verified in register repo 2026-07-12):**
  - `WorkspaceStorePostgres.scala` exists; `workspaceStore.backend` accepts
    `"postgres"` via `REGISTER_WORKSPACE_STORE_BACKEND`.
  - Connection config reads `REGISTER_DB_HOST` / `REGISTER_DB_PORT` /
    `REGISTER_DB_NAME` / `REGISTER_DB_USER` / `REGISTER_DB_PASSWORD` and
    `REGISTER_FLYWAY_URL` (all `${?ENV}` hooks in `application.conf`).
  - **Flyway migrates the schema on server startup** — no separate migration
    Job needed, but the DB/role must exist and be reachable before/at boot, and
    the register app must have DDL on its own schema (ADR-INFRA-006 least-privilege).
  - Optional but recommended alongside: set `REGISTER_WORKSPACE_TTL` /
    `REGISTER_WORKSPACE_IDLE_TIMEOUT` (HOCON durations; `0` disables the reaper)
    so cluster workspaces aren't reaped on the 72h/1h defaults.

  **Steps (per ADR-INFRA-006 — SOPS secret per namespace, dedicated `register_app`
  role, NOT the shared `postgres` superuser):**
  1. **Provision the database + role.** The `postgresql` ArgoCD app currently
     provisions only the Keycloak DB. Add a `register` database and a
     `register_app` role with `GRANT` on its own schema (initdb/extra-scripts on
     the Bitnami chart, or a bootstrap Job). Superuser/keycloak creds stay in the
     `infra`-namespace `postgres-credentials` Secret — do not reuse them.
  2. **Create the two SOPS files** ADR-INFRA-006 prescribes: the initdb password
     fragment in `infra`, and `infra/secrets/register-db.enc.yaml` holding the
     app credential as a Secret in the `register` namespace (pattern: existing
     `spicedb-register.enc.yaml`; applied manually with `sops --decrypt | kubectl
     apply -f -` like the other SOPS secrets, BEFORE the register chart syncs).
  3. **Add DB env to `infra/helm/register/values.yaml`** `env:` block:
     `REGISTER_WORKSPACE_STORE_BACKEND=postgres`, `REGISTER_DB_HOST`
     (`postgresql.infra.svc.cluster.local`), `REGISTER_DB_PORT`, `REGISTER_DB_NAME`,
     `REGISTER_FLYWAY_URL`, and `REGISTER_DB_USER`/`REGISTER_DB_PASSWORD` via
     `valueFrom.secretKeyRef` → `register-db-credentials` (same shape as the
     existing `SPICEDB_TOKEN` secretKeyRef). Remove/replace the stale "in-memory
     for workspace metadata" comment.
  4. **Startup ordering / mesh.** register and irmin are ArgoCD wave 4; postgres
     lives in `infra`. Confirm the register→postgres dependency tolerates the
     ambient-mesh programming lag the same way the register→irmin readiness gate
     does (ADR-031, `IRMIN_HEALTHCHECK_BUDGET`) — Flyway-at-boot will fail the pod
     into CrashLoopBackOff until Postgres + `NetworkPolicy`/`AuthorizationPolicy`
     for register→postgresql are programmed. May need a register→postgresql
     `AuthorizationPolicy`/`NetworkPolicy` allow rule (check `infra/k8s/network-policy`
     + istio policy) and possibly a DB readiness budget.
  5. **Verify:** roll the register pod; create a workspace via its capability URL;
     `kubectl delete pod` the register pod; confirm the workspace still resolves
     after the new pod is Ready. Add a BATS assertion under `tests/bats/` if the
     live-cluster suite covers workspace lifecycle.

  Update ADR-INFRA-006's "does not exist yet / in-memory storage" implementation
  note once landed. See register `docs/dev/TODO.md` item 5 (the app-side
  `WorkspaceStorePostgres` interval-encoding follow-up) for related detail.
- [ ] Chainsaw test framework — deferred; OPA unit tests + bats + conftest cover the same assertions (ADR-INFRA-005)
- [ ] CI workflows (`.github/workflows/ci.yaml`, `regression.yaml`) — create when GitHub Actions CI is set up (ADR-INFRA-005)

---

## Open — Housekeeping

- [ ] **Irmin chart moves to `3.11-p2`.** Only `3.11-p2` is in use. `infra/helm/irmin/values.yaml`
  still sets `tag: "3.11-p1"` (with its comments), and `Chart.yaml` sets `appVersion: "3.11-p1"`.
  register builds, tests and runs `local/irmin-prod:3.11-p2` (its `Dockerfile.irmin-prod`,
  `IrminClient.scala`, the BATS suites), and its Dockerfiles no longer build `-p1`. The chart moves
  before Irmin is next deployed to a cluster. What `-p2` changes over `-p1` is read from register's
  `Dockerfile.irmin-builder` for the comment.
- [ ] **Image Updater gets its own git write key, before the first GHCR image-repo point.**
  `writeBackConfig.method: "git"` in `infra/argocd/apps/image-updater.yaml` makes Image Updater
  commit with ArgoCD's repository credential, which `docs/tutorial-paths/gitops-rollout.md` §4
  keeps read-only, so its pushes are refused. The fix is `method: "git:secret:git-creds"` with a
  Secret `argocd/git-creds` holding a key with write access to this one repository, plus a
  rotation note. Giving ArgoCD's own credential write access instead would let the repo-server,
  which renders other vendors' charts, push to the branch the root Application deploys.

- [x] **Bootstrap doc restructure** — **done.** As-built shape: two bootstrap tracks reach a
  shared **Platform Ready** cut-off, then hand off to shared docs. The platform install is
  mechanism-divergent (k3d CLI by hand vs Terraform Helm provider), so each track keeps its
  own install steps: `MANUAL-BOOTSTRAP.md` (local k3d) and `TERRAFORM-BOOTSTRAP.md`
  (Hetzner). Platform Ready is **defined once** as the precondition section of
  `GITOPS-ROLLOUT.md` (a state to verify, not a separate doc). Everything from Platform Ready
  onward is shared: `SECRETS-BOOTSTRAP.md` → `GITOPS-ROLLOUT.md`, with the repetitive image
  build → push → rollout loop in `IMAGE-DEPLOY.md`. The ArgoCD ambient accommodations live
  once in `GITOPS-ROLLOUT.md §1`; environment differences in `GITOPS-ROLLOUT.md § Environment
  differences`.
- [ ] **Multi-Environment Values Overlay** — the image-repo axis and Keycloak's realm are DONE
  (ADR-INFRA-014, amended 2026-08-21 to decouple the image repo from the cluster): the
  home-built `register`/`irmin`/`frontend` charts have the image-repo overlay
  `values-localreg.yaml` + `values-ghcr.yaml` (`image.repository` local k3d registry ↔
  `ghcr.io/risquanter/*`, plus the `ghcr-pull` imagePullSecret), independent of the cluster;
  `keycloak` has the cluster overlay `values-local.yaml` + `values-hetzner.yaml` (realm file
  dev ↔ prod). The shared `values.yaml` keeps `image.tag` and `pullPolicy: IfNotPresent`. The
  ArgoCD Applications layer `values-localreg.yaml` by default (swap to `values-ghcr.yaml` for
  the GHCR points).
  **Still to fold into the same overlays:** register's ingress host
  (needs a settled local host convention), the cert issuer self-signed↔ACME (the
  `infra/k8s/shared`+`local`+`hetzner` raw-manifest split, still not started), and the
  production Keycloak hardening (`start` not `start-dev`, `KC_HOSTNAME_STRICT=true`).
  Code change (not doc-only).
- [ ] **Observability namespace**: `infra/helm/namespaces/values.yaml` declares an `observability` namespace with no ArgoCD app, no ADR, and no workloads. Review `docs/` and the `register` repo docs to determine scope, then either remove it (YAGNI) or link it to a concrete ADR and deployment plan. Input from register docs: the app exports OTLP (`OTEL_EXPORTER_OTLP_ENDPOINT`, default `localhost:4317`) and Wave 3 adds `authz.check.total` / `authz.check.latency_ms` metrics — an OTel collector + backend would give the SpiceDB rollout observability from day one.
- [ ] **Distributed tracing is not configured in the mesh.** Verified 2026-10-11 at
  `d66b5a8`. The `istiod` Helm release in `infra/terraform/modules/platform/main.tf`
  sets one value, `profile = ambient`, and no `meshConfig`. Istio emits trace spans
  only when a `Telemetry` resource names a tracing provider, or when
  `meshConfig.enableTracing` is set together with `meshConfig.extensionProviders`.
  Neither is present anywhere in this repository — no `kind: Telemetry`, no
  `meshConfig` key. **Consequence for the application:** no `traceparent` header is
  injected on requests reaching register, so no request can be correlated across the
  mesh boundary and register has no incoming trace to join. Decide alongside the
  observability-namespace item above: these are one piece of work, because a tracing
  provider needs a collector to point at.
- [ ] **Decide whether a collector is deployed at all, and in which environments.**
  The two items above both presume one. If cluster-wide tracing is not wanted yet,
  record that in an ADR and remove the `observability` namespace rather than leaving
  it as a reservation — an empty namespace reads as pending work indefinitely.
- [ ] **Decide what collects the application's log lines, which is a separate
  question from the three items above.** Those concern traces and metrics, which
  the application exports over the OpenTelemetry Protocol. Its log lines take a
  different route and are not part of that export: they go to standard output and
  stop there. The `register` repository's own entry records the application half —
  no OpenTelemetry log provider, no appender, a synchronous console appender — and
  states that whether logs should leave the process at all is open there.

  What this repository owns is what happens to them once they do leave. Nothing
  here collects a pod's standard output today: there is no log shipper, no
  aggregation backend, and the `observability` namespace named above is empty. So
  a log line written in a cluster survives only as long as the pod, and is read
  only by whoever runs `kubectl logs`.

  This is recorded as a kick-off point and is deliberately not designed here.
  Collecting standard output and ingesting an OpenTelemetry log pipeline are two
  different answers with different costs, and which one fits depends on decisions
  not yet made — including whether a collector is deployed at all. Two facts worth
  carrying into that examination: the application's error-handling work has
  deliberately made request-failure logging exhaustive, so the volume a cluster
  would collect is higher than it was; and no retention or access policy exists
  for it. The access half is the one that bears on security, because a log's
  readers are a wider and differently-privileged set than the holders of any one
  workspace key.

> **Telemetry responsibility boundary (settled 2026-10-11).** Every
> infrastructure-side telemetry concern is this repository's: whether a collector
> exists, whether the mesh emits spans, what the OpenTelemetry Protocol endpoint
> resolves to inside a cluster, and what is retained. The `register` repository owns
> only its own instrumentation — the typed identifiers it carries, the spans it
> opens, and what it exports. Register targets what Docker Compose supports for
> local development and treats that as sufficient; it carries no requirement for
> cluster observability and does not block on this list.
>
> The application-side counterpart is now
> `docs/dev/plans/PLAN-ERROR-WIRE-BOUNDARY.md` in the `register` repository, which
> absorbed the retired `PLAN-TELEMETRY-PLUMBING.md`. This note named two questions
> neither repository could rule alone. Work landed application-side on 2026-10-13
> answered the first outright and half of the second; the remaining half is this
> repository's.
>
> **Answered — register mints its own trace rather than joining one.** A Tapir
> request interceptor opens a single `SERVER` span around every request, so each
> span a service opens below it is a child carrying the same trace identifier. The
> reason it mints rather than joins is the finding in the tracing item above: no
> `traceparent` header reaches register, so there is no incoming trace to continue.
> If this repository later configures a tracing provider that does inject
> `traceparent`, register has to change to continue that trace instead of starting a
> new one. That change is the application side's to make, and this list is where it
> would be triggered from.
>
> **Answered — what register exports is its own configuration.** One setting selects
> between printing each span on the process's own output and sending it over gRPC to
> a collector. Local development uses the first, so register needs no collector in
> order to run, which is why it does not block on this list.
>
> **Still this repository's — what the endpoint resolves to in a cluster.**
> Register's default is `http://localhost:4317`, where 4317 is OpenTelemetry's own
> default port for its gRPC protocol. That address is correct only for a collector
> running beside the process, so a cluster deployment has to supply the real one.
>
> **One consequence that bears on the collector decision above.** A failure response
> register returns now carries the trace identifier of the request that failed, so a
> user can quote it from the screen, and every log line that request wrote is
> annotated with the same value. Without a collector the identifier still resolves
> inside register's own logs, which is where it is most often needed. With one it
> also resolves to a stored trace spanning the mesh. So a collector raises the value
> of an identifier users can already quote, rather than being what makes it work.

- [ ] **Move dependency resolution into the builder images when image builds reach CI.**
  Both application images resolve their Scala dependency tree during the image build
  — `register-prod` runs `sbt "server/update; commonJVM/update"` and `frontend-prod`
  runs `sbt "app/update; commonJS/update"` — and that layer is invalidated by any
  change to `build.sbt` or `project/`. It sits *below* the toolchain layer, so no
  builder base reaches it: `local/graalvm-builder` warms only the sbt launcher, and a
  frontend builder base would have the same limit. On a developer's machine the local
  Docker build cache hides the cost. On an ephemeral CI runner there is no cache, so
  every build pays it in full, and it will be the dominant cost of the image pipeline.
  Two candidate shapes, to decide when that pipeline is designed: bake a warm coursier
  cache into the builder images and rebuild them on dependency changes rather than only
  on toolchain changes, or mount a persistent cache into the build. Pipeline owner:
  `register` TODO item 39 (image creation moving to GitHub Actions). Current image
  layout and its rationale: `register` ADR-026 §4.
- [ ] **ADR-INFRA-010 names a lookup the application no longer has.** Its context says
  the application "calls `check()` and `listAccessible()`". `register` removed
  `listAccessible` on 2026-11-10 (`PLAN-UES-UNIFIED-ERROR-SHAPE.md` §3.6): it had no
  caller, and its one planned consumer waits on a Layer 1 decision recorded in
  `register`'s `AUTHORIZATION-PLAN.md` L1.4. The application calls `check()` only.
  Correct the sentence when the record is next touched; nothing in this repository's
  manifests depends on the lookup, and whether the service account keeps its
  `lookup_resources` read scope is this repository's call.
- [ ] **Cross-repo status alignment**: done 2026-07-04; re-run 2026-07-05 against code (found AUTH-PHASES.md stale); **re-run 2026-07-06 — all three flagged app-side blockers confirmed resolved in code** (`register.spicedb` block, `BootstrapProvisionerSpiceDB`, server-it T-S1–T-S10), and AUTH-PHASES.md itself has since been refreshed to match (`85ebbd9`). **No app-side code blocker remains on the L2 critical path** — only an image deploy. Next re-run trigger: register image deployed to cluster (then re-verify Step 2 §auth-mode-switch status codes and Step 4 BATS suites live).

---

## Operational Notes

- **After-sleep recovery**: the k3d cluster may need `scripts/post-sleep-recover.sh` after laptop suspend. Run it before testing if pods are in CrashLoopBackOff or waypoint is unhealthy.
- **Conftest**: 880 assertions across 8 policies. Run `./tests/run-regression.sh --static-only` for offline validation.
- **Live tests**: `bats tests/bats/` requires a running cluster with the waypoint healthy.
