# PLAN-TLS — Transport security: TLS on every connection between pods, mutual where the software supports it

**Status:** Draft. It confers no implementation coverage. TLS-D-1 is ruled. TLS-D-2, TLS-D-3 and TLS-D-4 are open, and each waits for a check named in §8. The checks need the cluster of PLAN-EGC.
**Written:** 2026-11-14
**Depends on:** `docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md` landed. Nothing here runs on Istio.
**Built from:** §3.4 and decisions EGC-D-3 and EGC-D-6 of `docs/archive/plans/ARCHIVE-PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md`.
**Decision labels:** `TLS-D-<n>`, numbered from 1 in this document.

---

## 1. Goal

Every connection that crosses a pod boundary is encrypted with TLS (Transport Layer Security), and each end checks the other's certificate wherever the server software can check a client certificate. No certificate and no private key is produced by a build or stored in git. The deployment declares which certificates exist, and the cluster issues and renews them.

The plan exists because PLAN-EGC removes the service mesh. The mesh encrypted every pod-to-pod connection and proved each caller's identity, without the applications taking part. `docs/THREAT-CATALOG.md` findings H3 and M5 record that the database and ArgoCD connections relied on it. After PLAN-EGC the only encryption left is Cilium WireGuard between nodes, which does nothing between two pods on one node. The number of services is small, so configuring each connection directly is practical.

## 2. Terms

- **Certificate.** A signed statement binding a name to a public key. The holder proves the name by using the matching private key.
- **CA** (certificate authority). The key that signs certificates. An endpoint trusts a certificate when a CA it trusts signed it.
- **One-way TLS.** The client checks the server's certificate. The server learns nothing about the client from TLS.
- **Mutual TLS**, written mTLS. Both ends present a certificate and each checks the other's. The server then knows which workload is calling.
- **cert-manager.** The controller, already installed, that turns a `Certificate` object into a key and a signed certificate inside a Kubernetes `Secret`, and renews it before it expires.
- **Issuer.** The cert-manager object that says which CA signs. The cluster has one today, `selfsigned-local` in `infra/k8s/cert-manager/selfsigned-issuer.yaml`.

## 3. Who is responsible for what

This is the division the plan is designed around. It follows the GitOps rule that git holds the desired state and holds no secret in the clear.

| Stage | Owner | Produces | Never holds |
|---|---|---|---|
| Build | the `register` repository's image builds | an image that can serve and use TLS, reading the certificate, the key and the CA from file paths given in its environment | any certificate or key |
| Deploy | this repository, applied by ArgoCD | `Certificate` objects, the volume mounts that deliver them, the settings that make each server demand TLS, the policies that test it | any private key |
| Run | cert-manager, inside the cluster | the private keys and signed certificates, in `Secret` objects, renewed on schedule | — |

One connection, run through. Git holds a `Certificate` named `postgresql-tls`. ArgoCD applies it. cert-manager creates a key in the cluster, has the internal CA sign a certificate for the name `postgresql.infra.svc.cluster.local`, and writes both to a `Secret`. The PostgreSQL pod mounts that `Secret`. The register pod mounts its own, `register-client-tls`, issued the same way. Register connects, checks PostgreSQL's certificate against the CA, and presents its own. PostgreSQL checks it against the same CA. No person and no pipeline ever saw either key.

The consequence for a build: an image is identical in every environment, and rebuilding it never changes a certificate. The consequence for a deployment: adding a connection is a reviewed change in git, and revoking one is deleting its `Certificate`.

## 4. Design

### 4.1 The internal CA

`selfsigned-local` cannot be used for this. A self-signed issuer signs each certificate with that certificate's own key, so two certificates it issues share no CA and neither end can verify the other. An internal CA is added in three objects.

```yaml
# infra/k8s/cert-manager/internal-ca.yaml  (new)
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: register-internal-ca
  namespace: cert-manager
spec:
  isCA: true
  commonName: register-internal-ca
  secretName: register-internal-ca
  duration: 87600h              # 10 years, chosen here: the root is replaced by re-creating the cluster, not by rotation
  privateKey: { algorithm: ECDSA, size: 256 }
  issuerRef: { name: selfsigned-local, kind: ClusterIssuer }
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: register-internal
spec:
  ca:
    secretName: register-internal-ca
```

The CA's key is created in the cluster and exists only in the `Secret` `register-internal-ca` in the `cert-manager` namespace. It is not in git and not in SOPS. Losing the cluster loses the CA, and a new cluster issues every certificate again from a new one.

The public ingress certificate `register-tls` is unaffected. It stays on `selfsigned-local` locally and moves to an ACME issuer on Hetzner, as `selfsigned-issuer.yaml` already states.

### 4.2 How a workload gets its certificate and the CA

Each workload gets one `Certificate` in its own namespace. For a CA issuer, cert-manager writes three keys into the `Secret`: `tls.crt`, `tls.key` and `ca.crt`. The workload mounts its own `Secret` and reads the CA from `ca.crt`. No `Secret` crosses a namespace, which ADR-INFRA-006 forbids.

```yaml
# pattern, shown for PostgreSQL
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: postgresql-tls
  namespace: infra
spec:
  secretName: postgresql-tls
  duration: 2160h               # 90 days, cert-manager's default
  renewBefore: 720h             # 30 days, cert-manager's default of one third
  privateKey: { algorithm: ECDSA, size: 256, rotationPolicy: Always }
  dnsNames:
    - postgresql.infra.svc.cluster.local
    - postgresql.infra.svc
    - postgresql
  usages: [server auth]
  issuerRef: { name: register-internal, kind: ClusterIssuer }
```

A client certificate differs in two fields: `usages: [client auth]`, and a `commonName` naming the workload, for example `register`. The server maps that name to what the client may do.

### 4.3 The connections

The table lists every connection that crosses a pod boundary after PLAN-EGC. The archived plan's table had seven rows. Re-reading the request path added four it had missed: the proxy to the frontend, the frontend to register, the proxy to Keycloak, and SpiceDB and Keycloak to PostgreSQL.

"Server can check a client" is the fact TLS-D-1 turns on. Where it says unverified, the check in §8 settles it.

| # | Connection | Server side | Client side | Server can check a client |
|---|---|---|---|---|
| 1 | Envoy Gateway → frontend (nginx), 8080 | nginx `ssl_certificate`, `ssl_verify_client on`, `ssl_client_certificate` | `BackendTLSPolicy` on the `frontend` Service, client certificate through the `EnvoyProxy` resource | yes, nginx; Envoy Gateway presenting one is unverified, T-1 |
| 2 | frontend → register, 8090 | a TLS listener in the register server | nginx `proxy_ssl_certificate`, `proxy_ssl_verify on`, `proxy_ssl_trusted_certificate` | unverified, T-2 |
| 3 | register → Irmin, 8080 | `irmin graphql` is started with `--port`, `--address` and `--root` and no TLS option | register's Irmin client | TLS-D-2 |
| 4 | register → PostgreSQL, 5432 | the chart's TLS setting; `pg_hba.conf` lines of type `hostssl` with `clientcert=verify-full` | JDBC `sslmode=verify-full`, `sslrootcert`, `sslcert`, `sslkey` | yes, PostgreSQL; the key format the JDBC driver accepts is unverified, T-3 |
| 5 | Keycloak → PostgreSQL | as 4 | `KC_DB_URL` with the same parameters | yes |
| 6 | SpiceDB → PostgreSQL | as 4 | the datastore connection URI with the same parameters | yes |
| 7 | register → SpiceDB, and the schema runner → SpiceDB | `--grpc-tls-cert-path`, `--grpc-tls-key-path` | the client's CA bundle | unverified, T-4; the preshared key of ADR-INFRA-015 stays in either case |
| 8 | Envoy Gateway → OPA, 9191 | the external-authorization plugin's listener; its documented settings name no TLS option | `BackendTLSPolicy` on the `opa` Service | unverified, T-5 |
| 9 | Envoy Gateway → Keycloak, 8080 | Keycloak's HTTPS listener (`KC_HTTPS_CERTIFICATE_FILE`, `KC_HTTPS_CERTIFICATE_KEY_FILE`) | `remoteJWKS` with a backend reference and a `BackendTLSPolicy` | not needed: the keys fetched are public |
| 10 | browser → ArgoCD server | `server.insecure=false` with a `Certificate` | the ArgoCD route re-encrypts through a `BackendTLSPolicy` | not applicable: the client is a person with a session |
| 11 | kubelet → probe ports | — | — | outside this plan: a probe comes from the node, and each probe port stays plain and serves health only |

`sslmode=verify-full` is chosen over `verify-ca` for rows 4 to 6. `verify-ca` accepts any certificate the CA signed. `verify-full` also checks that the certificate names the host connected to, so one workload's certificate cannot stand in for the database.

Row 9 has a second effect to check. The JWT issuer string in `infra/k8s/gateway/httproute-authenticated.yaml` is `http://keycloak.infra.svc.cluster.local/realms/register`, and Keycloak writes the issuer into every token from the address it was reached at. Moving the key fetch to HTTPS must not change the issuer string in tokens. Check T-6.

### 4.4 Failing closed

Every server is configured to refuse a plain connection, and every client to refuse a server without a valid certificate. The purpose is the one EGC-D-3 states: a layer removed later must make the connection fail and not downgrade it. `tests/bats/encryption.bats` asserts both directions per row: the plain attempt is refused, and the verified attempt succeeds.

### 4.5 Renewal

cert-manager replaces the files in the `Secret` 30 days before expiry, and the kubelet updates the mounted files. Whether the process then uses the new certificate depends on the process. Envoy reloads by itself. nginx and PostgreSQL reload on a signal. A JVM-built native image reads its key material once at start. How each workload picks up a renewed certificate is TLS-D-4.

## 5. Decisions

**TLS-D-1 — ruled on 2026-11-14: mutual TLS wherever the server software can check a client certificate.** The user's words: "the goal would be preferably a state where the TLs is actually mtls where we can do it". This replaces the sentence in the archived plan's EGC-D-3 that client identity "is replaced by Cilium's label identity … not by client certificates". The rule applied to a row of §4.3: if the server can demand and check a client certificate, it does, and the client presents one. If it cannot, the row is one-way TLS, the existing credential stays the proof of the caller (the database password, the SpiceDB preshared key), and the plan records the row as one-way with the reason. Cilium's rule on the port stays in both cases.

**TLS-D-2 — open: how the register → Irmin connection is protected.**
Irmin's command takes no TLS option as far as its start command in `register/containers/prod/Dockerfile.irmin-prod` shows. Check T-7 confirms or corrects that. If it has none, the options are these.

- **A) A TLS-terminating second container in the Irmin pod.** A small proxy listens on the pod's port with a certificate, checks register's client certificate, and forwards to Irmin on the loopback address. Irmin itself listens on loopback only. Pros: mutual TLS on the wire; the Irmin image is unchanged. Cons: one more container to pin, patch and probe; the proxy is a new external artifact under ADR-INFRA-012 unless nginx, already used for the frontend, serves. Example: `cilium monitor` shows only encrypted bytes between the two pods, and a pod without register's certificate is refused at the handshake.
- **B) Irmin as a second container in the register pod.** Two containers in one pod share a network namespace, so register reaches Irmin on the loopback address and the connection never crosses a pod boundary. Pros: no TLS is needed and no proxy; the Irmin port disappears from the network. Cons: the store's volume attaches to the register pod, so the pod can no longer be recreated freely on another node; register and Irmin restart together; the two charts merge. Example: `kubectl -n register get pods` shows one pod with two containers, and no `irmin` Service exists.
- **C) Leave it plain under the Cilium rule and record it.** Pros: no work. Cons: the tree data crosses the pod network in the clear on a single node, and the catalog says so. Example: `cilium monitor` on the node shows a GraphQL body.

The optional OCaml migration in `register/docs/dev/plans/PLAN-OEM-OCAML-EIO-MIGRATION.md` links Irmin into the server process and removes this connection. It is unscheduled, so it is not an answer for this plan.

Recommendation: none until T-7 has run, because an Irmin TLS option would remove the question.

**TLS-D-3 — open: what the OPA row becomes if its listener cannot serve TLS.**
Check T-5 settles whether the external-authorization listener can serve TLS. If it can, the row is configured like the others and nothing is decided. If it cannot, the options mirror TLS-D-2: a TLS-terminating container in the OPA pod, or the row recorded as plain under the Cilium rule. What crosses on this connection is the request's headers, including the token, and up to 8192 bytes of the body. Weighed after T-5.

**TLS-D-4 — open: how a workload starts using a renewed certificate.**
- **A) Each workload reloads by itself.** Envoy does. nginx and PostgreSQL need a signal, sent by a small container in the pod that watches the mounted files. Register needs code that re-reads its key material. Pros: no restart, no new cluster component. Cons: register-side code, and one watcher per pod that needs a signal. Example: a certificate renews and no pod restarts.
- **B) A controller restarts workloads whose `Secret` changed.** Pros: one mechanism for every workload; no application code. Cons: a new external artifact with cluster-wide read access to `Secret` objects, which needs the ADR-INFRA-012 review; each renewal restarts the pod. Example: a certificate renews and the Deployment rolls.
- **C) Restart on a schedule shorter than the renewal window.** A CronJob in each namespace runs a rollout restart every 14 days, well inside the 30-day window. Pros: no new artifact and no application code. Cons: restarts that are not needed; a Role allowing the CronJob to patch Deployments. Example: every second Monday each workload rolls, whether or not its certificate changed.

Recommendation: none yet. It depends on check T-2, which shows what register's listener can do.

## 6. Work in the `register` repository, named once

Register's images must be able to do what §4.3 asks of them. That is register's work under its own plan gate, and phase 0 records it in `register/docs/dev/TODO.md`.

- The register server serves TLS on 8090 and can demand a client certificate. Its probe port 8091 stays plain.
- The register server's clients for PostgreSQL, SpiceDB and Irmin accept a CA, a client certificate and a key from file paths in configuration. `infra/helm/register/values.yaml` notes today that the service URL type accepts `http`.
- The frontend image's nginx configuration serves TLS and checks a client certificate on 8080, and presents one to register.
- All of it is off by default, so Docker Compose and the test suites run unchanged.

## 7. Phases

| Phase | Work | Done when |
|---|---|---|
| 0 | Run checks T-1 to T-7. Rule TLS-D-2 to TLS-D-4. Write ADR-INFRA-019 (§9). Update `.claude/skills/infra-adr-constraints/SKILL.md`. Record §6 in `register/docs/dev/TODO.md`. | the open-decisions list is empty; this plan is then completed with the settings the checks confirmed and presented for approval |
| 1 | The internal CA of §4.1. The `ClusterIssuer` kind is already on the `platform` AppProject's whitelist. | `kubectl get clusterissuer register-internal` reports Ready |
| 2 | Rows 4 to 6: PostgreSQL server TLS and client certificates for register, Keycloak and SpiceDB. | T-8 passes for rows 4 to 6 |
| 3 | Rows 7 and 10: SpiceDB and ArgoCD. | T-8 passes for rows 7 and 10 |
| 4 | Rows 1, 2, 8 and 9: the edge's backends, with register's and the frontend's new images. | T-8 passes for rows 1, 2, 8 and 9 |
| 5 | Row 3 per TLS-D-2. Renewal per TLS-D-4. | T-8 passes for row 3; T-9 passes |
| 6 | `docs/THREAT-CATALOG.md` findings H3 and M5 closed and the invariant replaced. `SECURITY-FLOW.md` and the tutorial set updated. | a reader of `SECURITY-FLOW.md` finds each connection with its TLS mode |

## 8. Verification

Checks T-1 to T-7 are premises. They run in phase 0, before any design in this plan is final.

| Check | Command | Settles |
|---|---|---|
| T-1 proxy presents a client certificate | configure `backendTLS.clientCertificateRef` on an `EnvoyProxy` resource at the pinned Envoy Gateway version; request through the gateway to an nginx with `ssl_verify_client on` | whether row 1 can be mutual. `200` means yes |
| T-2 register can demand a client certificate | in the `register` repository: the server's HTTP library configured for TLS with client authentication required, built as the native image; `curl --cert` with and without a certificate | whether row 2 can be mutual, and what TLS-D-4 option A needs |
| T-3 key format for JDBC | a `Certificate` with `privateKey.encoding: PKCS8`; register connects with `sslkey` pointing at it | whether the driver reads cert-manager's PEM key, or needs the DER output format |
| T-4 SpiceDB and client certificates | `spicedb serve --help` in the pinned image, for an option naming a client CA | whether row 7 can be mutual |
| T-5 OPA listener TLS | `opa run --help` in the pinned image, and the plugin's documented settings at that version | whether row 8 has TLS at all; otherwise TLS-D-3 |
| T-6 issuer string | fetch a token after Keycloak serves HTTPS; decode its `iss` claim | the issuer string is unchanged |
| T-7 Irmin TLS option | `docker run --rm local/irmin-prod:3.11-p2 graphql --help` | whether TLS-D-2 exists |

| Check | Command | Expected |
|---|---|---|
| T-8 each row, both directions | per row in `tests/bats/encryption.bats`: one plain attempt, one attempt without a client certificate where the row is mutual, one verified attempt. For row 4: `psql "host=postgresql sslmode=disable"`, `psql "host=postgresql sslmode=verify-full sslrootcert=…"` without `sslcert`, and the same with `sslcert` and `sslkey` | the first two are refused; the third returns a result |
| T-9 renewal | `cmctl renew postgresql-tls -n infra`; then T-8 for row 4 | passes with the new certificate, by the mechanism TLS-D-4 rules |
| Suite | `mise run test` | exit code 0, strict mode |

`cmctl` is cert-manager's command-line tool. It is not in `mise.toml` today. Adding it follows ADR-INFRA-017 and ADR-INFRA-012 at tier T4.

## 9. Decision-record alignment

| Record | Effect |
|---|---|
| ADR-INFRA-019 (new, this plan) | The responsibilities of §3. The internal CA. Mutual TLS per TLS-D-1. Failing closed. The table of connections. |
| ADR-INFRA-018, written by PLAN-EGC | Gains a pointer to ADR-INFRA-019 for the second layer of EGC-D-3. |
| ADR-INFRA-006 | Compliant. No `Secret` crosses a namespace, and no key is committed. A new section records that certificate keys are created in the cluster and are outside SOPS. |
| ADR-INFRA-015 | §1 stands. The preshared key stays whether or not row 7 is mutual. |
| ADR-INFRA-012, ADR-INFRA-016 | Bind any container added under TLS-D-2, TLS-D-3 or TLS-D-4. |
| ADR-INFRA-002 | A TLS-terminating container in front of a fail-closed component inherits its replica rule. |
| ADR-INFRA-003 | The `Certificate` kind is added to the namespace whitelist of each AppProject that gains one. That is decision trigger 1 of the working protocol, and phase 0 presents the exact whitelist change. |

## 10. File scope

This is not the final inventory. It is written when phase 0 has ruled the open decisions.

Created: `infra/k8s/cert-manager/internal-ca.yaml`; one `Certificate` manifest per workload; `docs/adr/ADR-INFRA-019.md`.

Modified: `infra/argocd/apps/postgresql.yaml`; `infra/helm/register/`, `infra/helm/frontend/`, `infra/helm/irmin/`, `infra/helm/keycloak/`, `infra/helm/opa/`, `infra/helm/spicedb/`; `infra/terraform/modules/platform/main.tf` (the ArgoCD `server.insecure` setting); `infra/k8s/gateway/` (`BackendTLSPolicy` objects and the `EnvoyProxy` resource); `infra/argocd/projects/`; `tests/bats/encryption.bats`; `tests/conftest/policy/`; `mise.toml`; `docs/THREAT-CATALOG.md`, `docs/SECURITY-FLOW.md`, `docs/GITOPS-OPERATIONS.md`, `docs/TODO.md`; `.claude/skills/infra-adr-constraints/SKILL.md`.

## 11. Terminology impact

`docs/GITOPS-OPERATIONS.md` gains glossary rows for "Internal CA", "Mutual TLS" and "BackendTLSPolicy". Register's `docs/user/TERMINOLOGY.md` section 8.1 lists the peer zone's three services and says nothing about how a connection to them is protected. It is unaffected.

## 12. Sources outside the repositories

- Envoy Gateway backend TLS: https://gateway.envoyproxy.io/docs/tasks/security/backend-tls/
- The OPA Envoy plugin's settings, basis of row 8: https://github.com/open-policy-agent/opa-envoy-plugin/blob/main/README.md
- cert-manager CA issuer: https://cert-manager.io/docs/configuration/ca/
- PostgreSQL client certificate authentication: https://www.postgresql.org/docs/current/auth-cert.html
