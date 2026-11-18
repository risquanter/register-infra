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

A client certificate differs in three fields: `usages: [client auth]`, a `commonName`, and a `uris` entry naming the workload, for example `spiffe://cluster.local/ns/register/sa/register`. The server maps a name to what the client may do. PostgreSQL reads the `commonName`: with `clientcert=verify-full` it must equal the database user, so register's is `register_app`, the user of PLAN-EGC §3.12. The SpiceDB proxy of §4.6 reads the URI, because Envoy matches a principal on the URI SAN before the subject.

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
| 7 | register → SpiceDB, 8080, and the schema runner → SpiceDB, 50051 | a proxy container in each SpiceDB pod ends TLS on both ports and requires a client certificate (§4.6); SpiceDB listens on the pod's loopback address only | register's SpiceDB client with its CA, certificate and key; the runner the same | yes, the proxy. The proxy admits register to `POST /v1/permissions/check` and `POST /v1/relationships/write`, and the runner to its schema methods. The preshared key of ADR-INFRA-015 stays |
| 8 | Envoy Gateway → OPA, 9191 | the external-authorization plugin's listener; its documented settings name no TLS option | `BackendTLSPolicy` on the `opa` Service | unverified, T-5 |
| 9 | Envoy Gateway → Keycloak, 8080 | Keycloak's HTTPS listener (`KC_HTTPS_CERTIFICATE_FILE`, `KC_HTTPS_CERTIFICATE_KEY_FILE`) | `remoteJWKS` with a backend reference and a `BackendTLSPolicy` | not needed: the keys fetched are public |
| 10 | browser → ArgoCD server | `server.insecure=false` with a `Certificate` | the ArgoCD route re-encrypts through a `BackendTLSPolicy` | not applicable: the client is a person with a session |
| 11 | kubelet → probe ports | — | — | outside this plan: a probe comes from the node, and each probe port stays plain and serves health only |

`sslmode=verify-full` is chosen over `verify-ca` for rows 4 to 6. `verify-ca` accepts any certificate the CA signed. `verify-full` also checks that the certificate names the host connected to, so one workload's certificate cannot stand in for the database.

Row 9 has a second effect to check. The JWT issuer string in `infra/k8s/gateway/httproute-authenticated.yaml` is `http://keycloak.infra.svc.cluster.local/realms/register`, and Keycloak writes the issuer into every token from the address it was reached at. Moving the key fetch to HTTPS must not change the issuer string in tokens. Check T-6.

Row 7 needs the proxy because SpiceDB's own TLS settings, `--grpc-tls-*` for its gRPC port and `--http-tls-*` for the HTTP port register uses, name a server certificate and no client CA. That was read from `spicedb serve --help` at v1.56.1, and the chart pins v1.53.0. With the proxy in place neither set is used, so the difference does not matter here.

### 4.4 Failing closed

Every server is configured to refuse a plain connection, and every client to refuse a server without a valid certificate. The purpose is the one EGC-D-3 states: a layer removed later must make the connection fail and not downgrade it. `tests/bats/encryption.bats` asserts both directions per row: the plain attempt is refused, and the verified attempt succeeds.

### 4.5 Renewal

cert-manager replaces the files in the `Secret` 30 days before expiry, and the kubelet updates the mounted files. Whether the process then uses the new certificate depends on the process. Envoy reloads by itself. nginx and PostgreSQL reload on a signal. A JVM-built native image reads its key material once at start. How each workload picks up a renewed certificate is TLS-D-4.

### 4.6 The proxy in each SpiceDB pod

Ruled on 2026-11-16, in the session that ruled PLAN-EGC's EGC-D-7. SpiceDB cannot check a client certificate, so a second container in each SpiceDB pod does. The container is Envoy. Its image is the one Envoy Gateway v1.9.3 runs for the edge proxy, `docker.io/envoyproxy/envoy:distroless-v1.39.5@sha256:9d84a586119a27b50437dbb01eccd4722832741539b1ed53c8e9d6da6067a6e0` (`DefaultEnvoyProxyImage` in `api/v1alpha1/shared_types.go` at `v1.9.3`), so no new external artifact enters.

What a request meets, in order:

```
register pod ──TLS 8080──▶ proxy (SpiceDB pod)   checks register's client certificate,
                                                  then the method and path
                           proxy ──127.0.0.1:18080──▶ SpiceDB HTTP gateway
runner pod ───TLS 50051──▶ proxy                  checks the runner's certificate and gRPC method
                           proxy ──127.0.0.1:15051──▶ SpiceDB gRPC
kubelet ──────plain 8081─▶ proxy                  GET /healthz only, forwarded to the HTTP gateway
```

Ports 8080 and 50051 stay the Service ports, so register's `SPICEDB_URL` host and both Cilium rules keep their ports. 18080 and 15051 are chosen here and exist on the loopback address only. 8081 is chosen here as the probe port.

A call register's code does not make is refused with 403 at the proxy. Register's two calls are at `AuthorizationServiceSpiceDB.scala:121` (`/v1/permissions/check`) and `BootstrapProvisionerSpiceDB.scala:56` (`/v1/relationships/write`) in the register repository.

**SpiceDB's own addresses**, in `infra/helm/spicedb/templates/deployment.yaml`:

```yaml
            - name: SPICEDB_GRPC_ADDR
              value: "127.0.0.1:15051"
            - name: SPICEDB_HTTP_ADDR
              value: "127.0.0.1:18080"
```

Its two `ports` entries and both probes move to the proxy container.

**The proxy container**, beside SpiceDB in the same pod template:

```yaml
        - name: proxy
          image: "{{ .Values.proxy.image.repository }}@{{ .Values.proxy.image.digest }}"
          args: ["-c", "/etc/spicedb-proxy/config/proxy.yaml"]
          ports:
            - { name: grpc,  containerPort: 50051, protocol: TCP }
            - { name: http,  containerPort: 8080,  protocol: TCP }
            - { name: probe, containerPort: 8081,  protocol: TCP }
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            runAsNonRoot: true
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - { name: proxy-config, mountPath: /etc/spicedb-proxy/config, readOnly: true }
            - { name: spicedb-tls,  mountPath: /etc/spicedb-proxy/tls,    readOnly: true }
          livenessProbe:
            httpGet: { path: /healthz, port: probe }
            initialDelaySeconds: 10
            periodSeconds: 30
            failureThreshold: 3
          readinessProbe:
            httpGet: { path: /healthz, port: probe }
            initialDelaySeconds: 5
            periodSeconds: 10
            failureThreshold: 3
```

The pod gains two volumes: `proxy-config` from the ConfigMap below, and `spicedb-tls` from the `Secret` of the server certificate.

**The proxy's configuration**, `infra/helm/spicedb/files/proxy.yaml` (new), loaded into a ConfigMap with `Files.Get` (ADR-INFRA-001 §1):

```yaml
static_resources:
  listeners:
    - name: http_mtls                     # register's calls
      address: { socket_address: { address: 0.0.0.0, port_value: 8080 } }
      filter_chains:
        - transport_socket:
            name: envoy.transport_sockets.tls
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
              require_client_certificate: true
              common_tls_context:
                alpn_protocols: ["h2", "http/1.1"]
                tls_params: { tls_minimum_protocol_version: TLSv1_2 }
                tls_certificates:
                  - certificate_chain: { filename: /etc/spicedb-proxy/tls/tls.crt }
                    private_key: { filename: /etc/spicedb-proxy/tls/tls.key }
                validation_context:
                  trusted_ca: { filename: /etc/spicedb-proxy/tls/ca.crt }
          filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: http_mtls
                route_config:
                  virtual_hosts:
                    - name: spicedb
                      domains: ["*"]
                      routes: [{ match: { prefix: "/" }, route: { cluster: spicedb_http } }]
                http_filters:
                  - name: envoy.filters.http.rbac
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBAC
                      rules:
                        action: ALLOW             # anything no policy allows is refused with 403
                        policies:
                          register:
                            principals:
                              - authenticated: { principal_name: { exact: "spiffe://cluster.local/ns/register/sa/register" } }
                            permissions:
                              - and_rules:
                                  rules:
                                    - header: { name: ":method", string_match: { exact: POST } }
                                    - or_rules:
                                        rules:
                                          - url_path: { path: { exact: /v1/permissions/check } }
                                          - url_path: { path: { exact: /v1/relationships/write } }
                  - name: envoy.filters.http.router
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
    - name: grpc_mtls                     # the schema runner's calls
      address: { socket_address: { address: 0.0.0.0, port_value: 50051 } }
      filter_chains:
        - transport_socket:               # the same TLS settings as http_mtls
            name: envoy.transport_sockets.tls
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
              require_client_certificate: true
              common_tls_context:
                alpn_protocols: ["h2", "http/1.1"]
                tls_params: { tls_minimum_protocol_version: TLSv1_2 }
                tls_certificates:
                  - certificate_chain: { filename: /etc/spicedb-proxy/tls/tls.crt }
                    private_key: { filename: /etc/spicedb-proxy/tls/tls.key }
                validation_context:
                  trusted_ca: { filename: /etc/spicedb-proxy/tls/ca.crt }
          filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: grpc_mtls
                route_config:
                  virtual_hosts:
                    - name: spicedb
                      domains: ["*"]
                      routes: [{ match: { prefix: "/" }, route: { cluster: spicedb_grpc } }]
                http_filters:
                  - name: envoy.filters.http.rbac
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBAC
                      rules:
                        action: ALLOW
                        policies:
                          runner:
                            principals:
                              - authenticated: { principal_name: { exact: "spiffe://cluster.local/ns/<runner namespace>/sa/runner" } }
                            permissions:
                              - url_path: { path: { exact: /authzed.api.v1.SchemaService/ReadSchema } }
                              - url_path: { path: { exact: /authzed.api.v1.SchemaService/WriteSchema } }
                  - name: envoy.filters.http.router
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
    - name: probe                         # kubelet, plain, health only
      address: { socket_address: { address: 0.0.0.0, port_value: 8081 } }
      filter_chains:
        - filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: probe
                route_config:
                  virtual_hosts:
                    - name: probe
                      domains: ["*"]
                      routes: [{ match: { path: /healthz }, route: { cluster: spicedb_http } }]   # any other path: 404
                http_filters:
                  - name: envoy.filters.http.router
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
  clusters:
    - name: spicedb_http
      type: STATIC
      load_assignment:
        cluster_name: spicedb_http
        endpoints: [{ lb_endpoints: [{ endpoint: { address: { socket_address: { address: 127.0.0.1, port_value: 18080 } } } }] }]
    - name: spicedb_grpc
      type: STATIC
      typed_extension_protocol_options:
        envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
          "@type": type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
          explicit_http_config: { http2_protocol_options: {} }
      load_assignment:
        cluster_name: spicedb_grpc
        endpoints: [{ lb_endpoints: [{ endpoint: { address: { socket_address: { address: 127.0.0.1, port_value: 15051 } } } }] }]
```

The configuration has no `admin` block, so the proxy serves no administration port. The runner's namespace does not exist yet. ADR-INFRA-011 adds it, and its name replaces `<runner namespace>` then.

**The certificates.** SpiceDB's server certificate is `spicedb-tls` in `infra`, in the pattern of §4.2, with the names `spicedb.infra.svc.cluster.local`, `spicedb.infra.svc` and `spicedb`. Register presents `register-client-tls`, the certificate it also presents to PostgreSQL in row 4, whose `uris` entry is the principal above. The runner's certificate is issued in its own namespace.

**Availability.** SpiceDB is fail-closed for register, so it runs two replicas with a PDB (ADR-INFRA-002). Each replica carries its own proxy, so the proxy inherits the rule with no change to the replica count.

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

Checks T-1 to T-7 are premises. They run in phase 0, before any design in this plan is final. T-4 tests the design of §4.6, which is ruled. The runner's two schema methods in §4.6 are checked against the runner's commands when ADR-INFRA-011's runner exists.

| Check | Command | Settles |
|---|---|---|
| T-1 proxy presents a client certificate | configure `backendTLS.clientCertificateRef` on an `EnvoyProxy` resource at the pinned Envoy Gateway version; request through the gateway to an nginx with `ssl_verify_client on` | whether row 1 can be mutual. `200` means yes |
| T-2 register can demand a client certificate | in the `register` repository: the server's HTTP library configured for TLS with client authentication required, built as the native image; `curl --cert` with and without a certificate | whether row 2 can be mutual, and what TLS-D-4 option A needs |
| T-3 key format for JDBC | a `Certificate` with `privateKey.encoding: PKCS8`; register connects with `sslkey` pointing at it | whether the driver reads cert-manager's PEM key, or needs the DER output format |
| T-4 the SpiceDB proxy | with the pod of §4.6 running: `curl --cacert ca.crt --cert register.crt --key register.key -X POST https://spicedb.infra:8080/v1/permissions/check …` from a register pod; the same to `/v1/schema/write`; the first again without `--cert`; `GET http://<pod-ip>:8081/healthz` | `200`, then `403`, then a refused handshake, then `200`. A `403` on the first means the principal string does not match the certificate's URI SAN, or SpiceDB's HTTP gateway cannot reach its own gRPC server on the loopback address |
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
| ADR-INFRA-015 | §1 stands: the preshared key stays. §6 records the proxy of §4.6 and the narrower residual it leaves. |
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
