# GitOps rollout — shared handoff from platform to GitOps

**Precondition:** Platform Ready (from any track), secrets applied ([secrets-load.md](secrets-load.md)), and — for the two paths that pull images from GHCR — the GHCR pull secret created ([ghcr-pull-create.md](ghcr-pull-create.md)) and the Helm values overlay committed ([overlay-ghcr.md](overlay-ghcr.md)).  
**Postcondition:** The root [App of Apps](../GITOPS-OPERATIONS.md#gitops-and-infrastructure) is applied, ArgoCD manages the whole stack from git, and the authentication chain is verified.

> **New to Kubernetes?** The [Glossary](../GITOPS-OPERATIONS.md#glossary) in the operations
> reference defines the background terms used throughout — pod, namespace, Secret, CRD and
> the rest. Terms that carry weight in a particular sentence are explained where they appear.

Everything from **"ArgoCD pods are Running"** onward. This sequence is **identical** for all
three points. A point is one combination of the two choices described in
[START-HERE.md](../START-HERE.md): which image repository holds the application images, and
which cluster runs them. Point 1 is the local registry on a local k3d cluster, point 2 is
GHCR on a local k3d cluster, and point 3 is GHCR on a Hetzner k3s cluster. Only two things
differ between them: how ArgoCD authenticates to the git repository, and which issuer signs
the ingress TLS certificate. Both are called out where they arise and collected in
[Environment differences](#environment-differences).

The boundary: the moment you `kubectl apply -f infra/argocd/apps/root.yaml` — after
that you stop running `kubectl`/`helm` by hand for anything in the GitOps layer.

> **Local port note.** The ArgoCD UI and API steps below forward a local port to the
> in-cluster service and use `localhost:9090`. The number is a free choice, not a
> requirement of ArgoCD: any unused local port works. 9090 is used here because the k3d
> loadbalancer already binds host ports `8080` and `8443`.

---

## Platform Ready — the precondition

**Platform Ready is the cut-off point**, not a separate stage. The cluster is Platform
Ready when all of the following hold:

| # | Component | Ready condition | Verify |
|---|---|---|---|
| 1 | **Cluster** | Single node, k3s with `flannel-backend=none`, `disable-network-policy`, `disable=traefik`. These switch off k3s's own networking and ingress, because Cilium and Istio replace them ([why each layer is configured this way](../GITOPS-OPERATIONS.md#platform-components--what-each-layer-is-and-why)). Hetzner adds `secrets-encryption=true`. | `kubectl get nodes` → one `Ready` node |
| 2 | **Cilium**, the pod network | Installed in `kube-system` as the cluster's [CNI](../GITOPS-OPERATIONS.md#networking-and-security) plugin. `cni.exclusive=false` is required so that Istio's own CNI plugin can be installed alongside it; `operator.replicas=1` suits a single node. | `cilium status --wait` |
| 3 | **Gateway API CRDs** | The standard channel applied. The Gateway API project splits its resources into a standard channel, holding the stable types such as `Gateway` and `HTTPRoute`, and an experimental channel; the channel names come from that project, not from this one. | `kubectl get crd gateways.gateway.networking.k8s.io` |
| 4 | **Istio in [ambient mode](../GITOPS-OPERATIONS.md#networking-and-security)** | `base`, `istio-cni`, `ztunnel` and `istiod` installed in `istio-system`. The [ztunnel](../GITOPS-OPERATIONS.md#networking-and-security) DaemonSet is Running. | `kubectl -n istio-system get pods` all Running; `istioctl version` |
| 5 | **cert-manager** | Installed in `cert-manager` with `crds.enabled=true`, so its `Certificate` and `ClusterIssuer` types exist before ArgoCD syncs manifests that use them. | `kubectl -n cert-manager get pods` all Running |
| 6 | **ArgoCD** | Installed in `argocd` with `server.insecure=true`, which disables ArgoCD's own TLS listener because the mesh will provide [mTLS](../GITOPS-OPERATIONS.md#networking-and-security) instead. Service type `ClusterIP`. | `kubectl -n argocd get pods` all Running |
| 7 | **[ArgoCD Image Updater](../GITOPS-OPERATIONS.md#gitops-and-infrastructure)** | Installed in `argocd`, `config.argocd.insecure=true`. | `kubectl -n argocd get pods -l app.kubernetes.io/name=argocd-image-updater` |
| 8 | **Image repository reachable** | Point 1, the local registry: the registry answers. Points 2 and 3, [GHCR](../GITOPS-OPERATIONS.md#gitops-and-infrastructure): the `ghcr-pull` Secret is present. | `curl -s http://k3d-registry.localhost:5000/v2/_catalog` (point 1; host port 5000 is the one this project picks in [registry-local-create.md](registry-local-create.md), and k3d fixes the `k3d-registry.` name) |

One-shot check:

```bash
kubectl get nodes
kubectl -n kube-system get pods
kubectl -n istio-system get pods
kubectl -n cert-manager get pods
kubectl -n argocd get pods
```

All pods `Running`/`Completed`, one node `Ready` → start below at step 1.

> **Note — Secret encryption at rest.** Hetzner k3s runs with `--secrets-encryption=true`,
> which encrypts Secret values in the datastore. k3d does not offer it. This is the only
> at-rest difference between the clusters. It is not a security gap for local development,
> because the k3d datastore lives inside a Docker container on your own workstation.

---

## Where this fits

| Step | Doc |
|---|---|
| Reach Platform Ready | [platform-local-byhand.md](platform-local-byhand.md) or [platform-local-terraform.md](platform-local-terraform.md) or [platform-hetzner-terraform.md](platform-hetzner-terraform.md) |
| Create + apply secrets | [secrets-load.md](secrets-load.md) |
| GHCR credential (points 2 & 3) | [ghcr-pull-create.md](ghcr-pull-create.md) |
| GHCR overlay (points 2 & 3) | [overlay-ghcr.md](overlay-ghcr.md) |
| **Enroll ArgoCD, connect git, apply root app, run tests** | **This guide** |
| Day-to-day GitOps workflow, repo layout, glossary | [GITOPS-OPERATIONS.md](../GITOPS-OPERATIONS.md) |

---

## 1) Enroll ArgoCD in the mesh

> **Why ArgoCD must be inside the mesh.** ArgoCD's `repo-server` executes code from the
> repository it renders: it runs Helm and Kustomize to turn the committed files into
> manifests. An attacker who poisons a chart or a git hook therefore gets code execution
> inside `repo-server`. Enrolling the namespace gives every pod in it a
> [SPIFFE](../GITOPS-OPERATIONS.md#networking-and-security) identity and makes pods authenticate each
> other, so even a fully compromised `repo-server` cannot impersonate the application
> controller or read its traffic.
>
> **Three policies must be applied before enrollment.** The ArgoCD chart ships none of
> its own, so one file is the whole of this namespace's network policy.
> `allow-hbone-intra-namespace` selects every pod for ingress, and a pod selected by any
> ingress policy is denied whatever that policy does not list — so applying it makes the
> namespace default-deny. `default-deny-ingress` states that posture outright instead of
> leaving it a side effect. The other two restore the traffic ambient mode needs.
>
> 1. **Health probes stop arriving from the node's address.** *Cause:* ztunnel rewrites the
>    source address of every kubelet probe entering a mesh-enrolled pod to `169.254.7.127`,
>    an operation called [SNAT](../GITOPS-OPERATIONS.md#networking-and-security). This is
>    ztunnel's own behaviour under ambient mode, not anything this project configures:
>    ztunnel is installed with chart defaults, and the address is fixed by Istio. It applies
>    to every mesh-enrolled namespace, so ArgoCD is only where this guide first meets it.
>    The probe therefore no longer arrives from a pod, and no selector-based rule can
>    match it, so the namespace's default-deny drops it at the pod's own interface. The
>    mechanism in full is
>    [ADR-INFRA-004 §4](../adr/ADR-INFRA-004.md#4-peerauthentication-strict-per-namespace).
>    *Symptom:* a probed component fails its liveness check and lands in
>    `CrashLoopBackOff` within a minute of enrollment. *Fix:* a
>    [CiliumNetworkPolicy](../GITOPS-OPERATIONS.md#networking-and-security) admitting
>    `169.254.7.127/32` to every pod in the namespace, and no other source. It is scoped
>    to the namespace rather than to named components so that adding a component cannot
>    leave a probe uncovered; `tests/bats/health-probes.bats` asserts that coverage holds.
>
>    **Why admitting an address is not a hole in the mesh.** Every other ingress rule in
>    this cluster is written in terms of identity: a pod selector, a namespace, or a
>    [SPIFFE](../GITOPS-OPERATIONS.md#networking-and-security) identity under STRICT
>    [mTLS](../GITOPS-OPERATIONS.md#networking-and-security), where nothing is admitted
>    without authenticating. This one rule is written in terms of an address, and an address
>    is a claim the sender makes about itself rather than a credential it proves. What makes
>    the claim safe to accept is the block the address falls in. `169.254.0.0/16` is reserved
>    by the IPv4 standard as link-local, and the reservation obliges every router to drop a
>    packet carrying such an address instead of forwarding it onward. A packet claiming this
>    source therefore cannot have crossed a router to arrive: it was created on the node's
>    own internal network, which is exactly where ztunnel creates it. Nothing outside the
>    node can claim the address.
>
> 2. **Pod-to-pod traffic stops arriving on the application's own port.** In ambient mode
>    every connection between enrolled pods is tunnelled as
>    [HBONE](../GITOPS-OPERATIONS.md#networking-and-security) (HTTP-Based Overlay Network Environment) on
>    TCP 15008, a port fixed by Istio. *Symptom:* under the default-deny above, a mesh
>    connection arrives on 15008 and matches no allow, so `server → redis` and
>    `server → repo-server` are dropped. *Fix:* a policy
>    that allows inbound traffic on 15008 from pods in the same namespace.
>
> All three policies live in `infra/k8s/network-policy/argocd.yaml` and **must** be
> applied before enrollment. They cannot be delivered by the `mesh-policy` ArgoCD Application,
> because ArgoCD needs a healthy `repo-server` and working `redis` connectivity in order to
> sync anything at all — the very connections these policies restore. Once the rollout is
> complete, `mesh-policy` takes ownership of the same file and reconciles it from then on.

```bash
# 1) Apply all three policies BEFORE enrolling: the declared default-deny, the
#    rule that admits the probe source, and the rule that admits HBONE on 15008.
kubectl apply -f infra/k8s/network-policy/argocd.yaml

# 2) Enroll the argocd namespace in the mesh.
kubectl label namespace argocd istio.io/dataplane-mode=ambient

# 3) Restart so all argocd pods are recreated cleanly inside the mesh.
kubectl -n argocd rollout restart deployment,statefulset
kubectl -n argocd rollout status deploy/argocd-repo-server --timeout=180s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=180s

# VERIFICATION: label set, all argocd pods Ready.
kubectl get namespace argocd --show-labels | grep dataplane-mode
kubectl -n argocd get pods
```

---

## 2) Rotate the ArgoCD admin password

ArgoCD generates a random admin password on install and stores it in the
`argocd-initial-admin-secret` Secret. Rotate it immediately and delete that Secret:
an auto-generated credential that stays in the cluster is a credential nobody is
tracking.

```bash
kubectl -n argocd port-forward svc/argocd-server 9090:80 &
PF_PID=$!
sleep 3

ARGOCD_PASS=$(kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d)

argocd login localhost:9090 --username admin --password "$ARGOCD_PASS" --insecure

read -r -s -p "New ArgoCD admin password: " NEW_PASS; echo
argocd account update-password \
  --account admin --current-password "$ARGOCD_PASS" --new-password "$NEW_PASS"

unset ARGOCD_PASS NEW_PASS
kubectl -n argocd delete secret argocd-initial-admin-secret
kill $PF_PID 2>/dev/null || true
```

---

## 3) Apply the encrypted secrets

The PostgreSQL, Keycloak, and SpiceDB workloads read their credentials from
Kubernetes Secrets that must exist **before** ArgoCD syncs them.

> **See [secrets-load.md §6](secrets-load.md#6-apply-the-secrets-to-the-cluster).**
> No decryption key is installed in the cluster. ArgoCD never decrypts anything; the
> operator decrypts locally and applies the resulting Secrets.

**Confirm all four are in place before section 6 hands the cluster to ArgoCD.** Run
this on returning to a cluster you have not used for a while, and after any session
that restarted or re-created workloads. It reads only.

```bash
for s in "infra postgres-credentials" \
         "infra keycloak-credentials" \
         "infra spicedb-credentials" \
         "register spicedb-preshared-key-register"; do
  set -- $s
  printf '%-10s %-32s ' "$1" "$2"
  keys=$(kubectl -n "$1" get secret "$2" -o jsonpath='{.data}' 2>/dev/null \
         | jq -c keys 2>/dev/null)
  [ -n "$keys" ] && echo "present $keys" || echo "MISSING"
done
```

The namespaces, Secret names and key names all come from the manifests in
`infra/secrets/` and the chart values that read them; none of them is a value you
choose. A cluster with the secrets loaded prints:

```
infra      postgres-credentials             present ["keycloak-db-password","postgres-password"]
infra      keycloak-credentials             present ["admin-password"]
infra      spicedb-credentials              present ["datastore-uri","db-password","preshared-key"]
register   spicedb-preshared-key-register   present ["spicedb-preshared-key"]
```

**Reading the output.** `present` followed by the full key list is the only passing
result: the Secret exists and holds every key a chart reads. A shorter key list means
the Secret exists with a key absent, which breaks the same workloads as a missing
Secret. `MISSING` means the Secret is not in that namespace at all.

Both failures have the same cause — the Secrets were never applied to this cluster, or
something removed them. *Symptom if you skip the check:* a workload reading the Secret
through a `secretKeyRef` never starts and reports `CreateContainerConfigError`, which
surfaces after ArgoCD has already synced everything else. *Fix:* apply them again with
[secrets-load.md §6](secrets-load.md#6-apply-the-secrets-to-the-cluster).

`kubectl -n infra get secrets` adds an `AGE` column, which is the sharper signal on a
cluster you are returning to: an age predating your current session shows the Secret
was not re-created along the way.

**Why this earns a command of its own.** A Secret is a cluster object, not a pod
resource. Restarting pods, re-creating deployments and enrolling a namespace in the
mesh have no path to one; deleting its namespace or the cluster does. So the check
almost always passes — and it is still worth running, because the failure it catches is
not a re-run. [THREAT-CATALOG M4](../THREAT-CATALOG.md) records that all four encrypted
files have a single `age` recipient, so if that key is gone the Secrets cannot be
produced from git again, and the credentials have to be re-created from scratch, with a
PostgreSQL re-initialise and a Keycloak re-provision behind it.

---

## 4) Connect ArgoCD to the git repository

ArgoCD keeps an allow list of the repositories it will fetch from, and a repository must
be on that list before any Application can reference it. How ArgoCD authenticates to the
repository is the one difference between clusters here:

| Environment | Method | Why |
|---|---|---|
| **Local (k3d)** | SSH [deploy key](../GITOPS-OPERATIONS.md#gitops-and-infrastructure) | Read-only, scoped to this one repository, and needs no hardware token inside the cluster |
| **Hetzner** | HTTPS with a [PAT](../GITOPS-OPERATIONS.md#gitops-and-infrastructure) | Same trust scope; a token is the simplest credential for a server with nobody logged in |

**Local — SSH deploy key:**

```bash
ssh-keygen -t ed25519 -C "argocd@register-dev" -f ~/.ssh/argocd_deploy_key -N ""
cat ~/.ssh/argocd_deploy_key.pub
# Add this public key at: GitHub repo → Settings → Deploy keys → Add deploy key
# Leave "Allow write access" UNCHECKED — ArgoCD only reads.

kubectl -n argocd port-forward svc/argocd-server 9090:80 &
PF_PID=$!; sleep 3
argocd login localhost:9090 --username admin --insecure
argocd repo add git@github.com:risquanter/register-infra.git \
  --ssh-private-key-path ~/.ssh/argocd_deploy_key \
  --insecure-skip-server-verification
kill $PF_PID 2>/dev/null || true
rm ~/.ssh/argocd_deploy_key   # ArgoCD stored it as a Secret; remove the disk copy
```

**Hetzner — HTTPS with a PAT:**

```bash
kubectl -n argocd port-forward svc/argocd-server 9090:80 &
PF_PID=$!; sleep 3
read -r -p "GitHub repo URL (https://github.com/org/repo): " GH_REPO
read -r -p "GitHub username: " GH_USER
read -r -s -p "GitHub PAT (read:repo scope): " GH_PAT; echo
argocd repo add "$GH_REPO" --username "$GH_USER" --password "$GH_PAT" --insecure
unset GH_USER GH_PAT
kill $PF_PID 2>/dev/null || true
```

> **Deploying from a fork?** Replace the repoURL in every file under `infra/argocd/`
> before applying the root app:
> ```bash
> grep -rl "git@github.com:risquanter/register-infra.git" infra/argocd/ \
>   | xargs sed -i "s|git@github.com:risquanter/register-infra.git|<your-fork-ssh-url>|g"
> ```

---

## 5) Ensure application images are in the registry

The root app deploys `register`, `irmin`, and `frontend` with `pullPolicy: IfNotPresent`,
which tells the node to use an image it already holds and to pull only when it has none.
The three images must therefore exist in the image repository before the root app syncs.
If one is missing, that Application reports `Degraded` and its pod sits in
`ImagePullBackOff`. Push the images first: [IMAGE-DEPLOY.md](../IMAGE-DEPLOY.md) covers the
build, push and rollout loop.

The upstream images (PostgreSQL, Keycloak, SpiceDB, OPA, nginx) are public and need no
action — the node pulls them from their own registries.

---

## 6) Apply the root App-of-Apps — the handoff

> **The single most important command.** The root Application points ArgoCD at
> `infra/argocd/apps/`. ArgoCD discovers every child Application there and deploys it.
> Adding a service later means adding one YAML file to that directory and pushing it.

```bash
# This is the LAST kubectl apply. After it, ArgoCD manages the GitOps layer.
kubectl apply -f infra/argocd/apps/root.yaml
```

ArgoCD then discovers and deploys:

| ArgoCD Application | What it deploys |
|---|---|
| `namespaces` | The `argocd`, `register`, `infra`, `observability` and `kyverno` namespaces, with their [Pod Security](../GITOPS-OPERATIONS.md#networking-and-security) labels, mesh enrollment labels and [LimitRanges](../GITOPS-OPERATIONS.md#core-kubernetes-concepts) |
| `kyverno` | Kyverno, the [admission controller](../GITOPS-OPERATIONS.md#core-kubernetes-concepts) that checks resources as they are submitted. [Sync wave](../GITOPS-OPERATIONS.md#gitops-and-infrastructure) 1, so it is in place before the workloads it checks |
| `postgresql` | PostgreSQL as a StatefulSet in `infra` |
| `keycloak` | Keycloak, the [identity provider](../GITOPS-OPERATIONS.md#authentication), in `infra` |
| `spicedb` | SpiceDB, the fine-grained authorization service, in `infra`. Sync wave 3 |
| `opa` | OPA in `register`, which the waypoint calls through [ext_authz](../GITOPS-OPERATIONS.md#networking-and-security) |
| `irmin` | Irmin, the GraphQL persistence backend, as a StatefulSet with a [PVC](../GITOPS-OPERATIONS.md#core-kubernetes-concepts) in `register` |
| `mesh-policy` | The Istio JWT and authorization policies, [PeerAuthentication](../GITOPS-OPERATIONS.md#networking-and-security), NetworkPolicies, RBAC, and the ingress Gateway |
| `register` | The application API server in `register` |
| `frontend` | The browser frontend, a single-page application served by nginx, in `register` |

---

## 7) Watch the sync

```bash
kubectl -n argocd port-forward svc/argocd-server 9090:80 &
PF_PID=$!; sleep 3
argocd login localhost:9090 --username admin --insecure

argocd app list
argocd app wait namespaces  --health --timeout 60
argocd app wait postgresql  --health --timeout 300
argocd app wait keycloak    --health --timeout 300
argocd app wait irmin       --health --timeout 120
argocd app wait mesh-policy --health --timeout 60
argocd app wait frontend    --health --timeout 60
argocd app wait register    --health --timeout 120
kill $PF_PID 2>/dev/null || true
```

---

## 8) Install the Istio waypoint

> **What a waypoint is, and why it is its own step.** Ambient mode has two proxy layers.
> ztunnel, already running, works at [layer 4](../GITOPS-OPERATIONS.md#networking-and-security): it
> encrypts and authenticates every connection between enrolled pods, but it does not read
> the HTTP message inside the connection. The waypoint is the layer 7 proxy — one Envoy
> instance per namespace — and it is the component that reads the request: it validates the
> JWT, strips forged identity headers, calls OPA to authorize the request, and applies
> Istio `AuthorizationPolicy` rules. The whole authentication chain described in
> [SECURITY-FLOW.md](../SECURITY-FLOW.md) runs in the waypoint. Until it is installed, the
> only protection in effect is ztunnel's connection-level mTLS.

```bash
# PREREQUISITE: register namespace exists (created by namespaces app, §6).
kubectl get ns register --show-labels | grep ambient

istioctl waypoint apply -n register --enroll-namespace

kubectl -n register get gateway
```

---

## 9) Verify the ingress gateway

The ingress Gateway terminates HTTPS on port 443, the standard HTTPS port, and is deployed
by the `mesh-policy` Application. There is deliberately **no plaintext listener on port
80**.

The one difference between clusters is which issuer signs the certificate. Locally a
self-signed `ClusterIssuer` signs it, which no client can verify, so `curl` is given `-k`
to skip verification. On Hetzner, cert-manager obtains a publicly trusted certificate over
ACME (Automatic Certificate Management Environment, the protocol Let's Encrypt uses). The
`Gateway` and `HTTPRoute` resources are identical in both cases.

```bash
kubectl -n register get gateway register-ingress
kubectl -n register get svc register-ingress-istio
kubectl -n register get secret register-ingress-tls

# End to end. Host port 8443 is the one the k3d loadbalancer binds; locally the
# certificate is self-signed, so -k skips verification.
curl -sk https://localhost:8443/ | head -1
```

---

## 10) Configure Keycloak

Keycloak is the identity provider: it authenticates users, issues JWTs, and publishes its
signing keys at a JWKS (JSON Web Key Set) endpoint. Istio fetches that key set and verifies
token signatures itself, so it does not call Keycloak once per request. Realm configuration
is stored in PostgreSQL rather than in git, which is why these steps are done by hand.

```bash
kubectl -n infra port-forward svc/keycloak 8081:80
# Open http://localhost:8081. Host port 8081 is a free choice; any unused port works.
```

Configure in the admin UI:
1. **Realm**: `register`
2. **Client `register-api`** — confidential, meaning it holds a client secret and is used by
   server-side code. Enable its service account.
3. **Client `register-web`** — public, meaning it holds no secret because it runs in the
   browser. Enable [PKCE](../GITOPS-OPERATIONS.md#authentication) in its place.
4. **User** — a test user with a password
5. **Realm roles** — `analyst` (read), `editor` (read and write), `team_admin`
6. **[Protocol mappers](../GITOPS-OPERATIONS.md#authentication)** — make sure the issued token
   carries `sub`, `email` and `realm_access.roles`. The waypoint copies those claims into
   the `x-user-id`, `x-user-email` and `x-user-roles` headers that the application reads;
   see [SECURITY-FLOW.md](../SECURITY-FLOW.md).

```bash
curl -s http://localhost:8081/realms/register/.well-known/openid-configuration | jq .issuer
curl -s http://localhost:8081/realms/register/protocol/openid-connect/certs | jq .keys[0].kid
```

---

## 11) Test the authentication chain

Each command below establishes one property of the chain, and the status it should return
is stated with it. Two things about how the requests are sent matter, because getting
either wrong makes a check pass while proving nothing:

- **Send through the gateway, not a port-forward to the application.** All the protections
  tested here live in the waypoint. A `kubectl port-forward` to `svc/register` connects
  straight to the pod and leaves the waypoint out of the path, so every check would pass
  for the wrong reason. Host port 8080 is mapped by k3d to the loadbalancer, which routes
  to the waypoint ([TESTING.md](../TESTING.md#curl-demo--defence-layers-02)). If the
  loadbalancer is unavailable, port-forward the waypoint itself —
  `kubectl -n register port-forward svc/waypoint 8080:80` — which keeps it in the path.
- **Use a protected route, not `/health`.** `/health` is deliberately public: both the
  `allow-capability-urls` AuthorizationPolicy and `allow.rego` exempt it, so it answers
  200 with no token at all. `/api/test-auth-required` is a route the application does not
  implement, which makes it a clean probe: if authentication passes, the request reaches
  the application and returns 404, and anything the waypoint rejects returns 401 or 403.

These are the same checks the regression suite runs as
[`tests/bats/header-security.bats`](../../tests/bats/header-security.bats) groups 2 and 3.
That file is the authoritative version; the test number is named beside each command so
the two can be kept in step.

```bash
INGRESS=${INGRESS:-http://localhost:8080}

# Obtain a token. Keycloak is reached by port-forward here because this step only
# fetches a credential — it does not test the chain. Host port 8081 is a free choice.
kubectl -n infra port-forward svc/keycloak 8081:80 &
KC_PF=$!; sleep 3
TOKEN=$(curl -s -X POST \
  "http://localhost:8081/realms/register/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=register-web \
  -d username=demo-editor -d password=editor-demo-2026 | jq -r .access_token)

# A request with no token is refused on a protected route (expect 401 or 403). — bats 2.2
curl -si "$INGRESS/api/test-auth-required" | head -1

# A forged identity header grants nothing on its own (expect 401 or 403). — bats 2.3
curl -si -H "x-user-id: 00000000-0000-0000-0000-000000000001" \
  "$INGRESS/api/test-auth-required" | head -1

# A forged identity header on the public route is stripped, not refused (expect 200).
# A 403 here means a DENY policy on identity headers has been reintroduced. — bats 2.4
curl -si -H "x-user-id: forged-value" "$INGRESS/health" | head -1

# A tampered token is rejected by the waypoint (expect 401 or 403). — bats 3.3
curl -si -H "Authorization: Bearer eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJmYWtlIiwiZXhwIjoxfQ.invalid" \
  "$INGRESS/api/test-auth-required" | head -1

# A valid token is accepted (expect 200, or 404 because the route is unimplemented).
# — bats 3.1
curl -si -H "Authorization: Bearer $TOKEN" "$INGRESS/api/test-auth-required" | head -1

# A valid token alongside a forged header is accepted, not refused (expect 200 or 404).
# This is the check that proves stripping works rather than denying. — bats 3.2
curl -si -H "Authorization: Bearer $TOKEN" \
  -H "x-user-id: forged-should-be-stripped" \
  "$INGRESS/api/test-auth-required" | head -1

# The decisive check: the application receives the token's own sub claim, never the
# forged value. Skip if the /debug/headers echo endpoint is not deployed. — bats 3.4
curl -s -H "Authorization: Bearer $TOKEN" "$INGRESS/debug/headers" \
  | jq -r '.headers["x-user-id"]'
echo "$TOKEN" | cut -d. -f2 | base64 -d 2>/dev/null | jq -r .sub   # must match the line above

kill $KC_PF 2>/dev/null || true

# Reaching the pod IP directly is blocked by NetworkPolicy, which is why the waypoint
# cannot be sidestepped. This is the network isolation check recorded as T1 in
# TESTING.md and as bats 4.1. Port 8091 is register's dedicated health-probe port,
# chosen by this project (infra/helm/register/values.yaml).
POD_IP=$(kubectl -n register get pods -l app.kubernetes.io/name=register \
  -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)
if [ -n "$POD_IP" ]; then
  kubectl run curltest --rm -i --restart=Never --image=curlimages/curl -- \
    curl -s --connect-timeout 5 "http://${POD_IP}:8091/health" \
    && echo "FAIL: direct pod access succeeded" || echo "PASS: direct pod access blocked"
fi

istioctl ztunnel-config workloads
kubectl get ns --show-labels | grep ambient
```

---

## 12) Post-deploy security verification

| # | Check | Command | Expected |
|---|---|---|---|
| 1 | Waypoint running | `kubectl -n register get gtw waypoint` | `PROGRAMMED: True` |
| 2 | OPA healthy | `kubectl -n register get pods -l app.kubernetes.io/name=opa` | `Running`, `Ready` |
| 3 | [PeerAuthentication](../GITOPS-OPERATIONS.md#networking-and-security) set to STRICT | `kubectl -n register get pa -o jsonpath='{..mode}'` | `STRICT` |
| 4 | JWT chain works | acquire token, decode, verify `aud`/`roles` | `aud: register-api` |
| 5 | [ROPC](../GITOPS-OPERATIONS.md#authentication) grant rejected **(production only)** | `bats tests/bats/opa-authz.bats` — GROUP 8, the ROPC rejection tests | 8.1, 8.2 PASS |
| 6 | [Conftest](../GITOPS-OPERATIONS.md#gitops-and-infrastructure) policy checks clean | `mise run test:static` | 0 failures |
| 7 | Waypoint configured to strip identity headers | `bats tests/bats/header-security.bats` — GROUP 1, structural verification of the Envoy filter chain | 1.1–1.5 PASS |

---

## Environment differences

Everything in the GitOps layer is portable as-is. The remaining differences fall
on the two axes from [START-HERE.md](../START-HERE.md).

**Image-repo axis** (independent of cluster — points 1 vs 2/3):

| Area | local-registry (point 1) | GHCR (points 2 & 3) |
|---|---|---|
| Application images | pushed to `k3d-registry.localhost:5000/*`; `IfNotPresent` | pushed to `ghcr.io/risquanter/*`; Image Updater tracks the digest; `IfNotPresent` |
| Overlay | `values-localreg.yaml` | `values-ghcr.yaml` (+ `ghcr-pull` secret) |

**Cluster axis** (local k3d vs Hetzner — points 1/2 vs 3):

| Area | Local (k3d) | Hetzner (k3s) |
|---|---|---|
| Git authentication for ArgoCD | SSH deploy key | HTTPS with a PAT |
| TLS issuer | self-signed `ClusterIssuer` | ACME / Let's Encrypt |
| Secrets at rest | not available in k3d | k3s `--secrets-encryption`, which uses the AES-CBC cipher |
| Keycloak realm | dev realm (`values-local.yaml`) | `register-realm-prod.json` (`values-hetzner.yaml`) |

---

## Day-to-day GitOps workflow

Editing files, committing, previewing (`argocd app diff`), the automated deploy loop,
the repo layout, and the glossary are in the shared operations reference:

- [GITOPS-OPERATIONS.md — Making changes](../GITOPS-OPERATIONS.md#making-changes--the-gitops-workflow)
- [GITOPS-OPERATIONS.md — The automated deploy loop](../GITOPS-OPERATIONS.md#the-automated-deploy-loop)
- [GITOPS-OPERATIONS.md — Repository layout](../GITOPS-OPERATIONS.md#repository-layout)
- [GITOPS-OPERATIONS.md — Troubleshooting](../GITOPS-OPERATIONS.md#troubleshooting)
