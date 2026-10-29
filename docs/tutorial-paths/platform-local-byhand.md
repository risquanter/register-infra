# Platform Ready — local k3d (by hand)

**Precondition:** mise active and Docker running (see [START-HERE.md § Step 0](../START-HERE.md)).  
**Postcondition:** Platform Ready — a local k3d cluster with Cilium, Istio ambient, cert-manager, ArgoCD, and ArgoCD Image Updater all Running.

This is the **by-hand track** for the local cluster (points 1 and 2). It installs
each platform component in order, one CLI at a time — useful for understanding what
each layer does before it is automated. The automated equivalent is
[platform-local-terraform.md](platform-local-terraform.md).

> **New to Kubernetes?** The [Glossary](../GITOPS-OPERATIONS.md#glossary) in the
> shared operations reference defines every term used below. Skim it before
> starting — you do not need to memorise anything, but having seen the terms once
> makes the rest easier to follow.

---

## Pinned versions

Every version below comes from this table. The automated track reads the same values
from `infra/terraform/envs/*/variables.tf`.

| Component | Version |
|---|---|
| **k3s** | `v1.30.0+k3s1` (k3d `--image rancher/k3s:v1.30.0-k3s1`) |
| **Cilium** chart | `1.17.0` |
| **Gateway API CRDs** | `v1.2.0` (standard channel) |
| **Istio** | `1.25.0` (istioctl pinned in `mise.toml`) |
| **cert-manager** chart | `1.17.0` |
| **ArgoCD** chart (argo/argo-cd) | `7.8.0` |
| **ArgoCD Image Updater** chart | `0.11.0` |

---

## The bootstrap boundary

Two layers exist in any GitOps-managed Kubernetes setup:

1. **Bootstrap layer** — things you install by hand, because ArgoCD does not yet
   exist. This guide covers the bootstrap layer.
2. **GitOps layer** — everything ArgoCD manages from git. Changes here happen by
   editing files in git and pushing.

The boundary is the moment you apply the root App-of-Apps in
[gitops-rollout.md](gitops-rollout.md).

---

## Prerequisites — Docker

Docker must already be installed and running — k3d runs k3s inside Docker containers.
The toolchain (`kubectl`, `helm`, `cilium`, `istioctl`, `argocd`) is installed by
`mise install` as part of Step 0 in [START-HERE.md](../START-HERE.md). If you have
not done that yet, go there first.

Confirm Docker is working:

```bash
docker info >/dev/null && echo "Docker is working"
```

---

## 1) Create the k3d cluster

> **Why these `--k3s-arg` flags**: each disables a bundled k3s component that a
> purpose-built replacement supersedes. `--flannel-backend=none` — Cilium is the
> CNI. `--disable-network-policy` — Cilium enforces NetworkPolicy. `--disable=traefik`
> — Istio handles ingress. kube-proxy and servicelb stay enabled — servicelb assigns
> the EXTERNAL-IP that the loadbalancer port mappings forward to.

```bash
# --image pins k3s to the Pinned versions table row.
# --registry-use wires the cluster to a local registry at k3d-registry.localhost:5000.
#   POINT 1 (local-registry): include this line — run registry-local-create.md first.
#   POINT 2 (GHCR): omit the --registry-use line — no local registry was created.
k3d cluster create register-dev \
  --image rancher/k3s:v1.30.0-k3s1 \
  --registry-use k3d-registry.localhost:5000 \
  --k3s-arg "--flannel-backend=none@server:0" \
  --k3s-arg "--disable-network-policy@server:0" \
  --k3s-arg "--disable=traefik@server:0" \
  --port "8443:443@loadbalancer" \
  --port "8080:80@loadbalancer" \
  --wait
```

k3d writes a kubeconfig and sets it as the active context:

```bash
kubectl cluster-info
kubectl get nodes
# Expected: one node in NotReady state — expected until Cilium is installed.
```

---

## 2) Install Cilium (CNI)

> **Why first.** The node stays `NotReady` until a CNI gives pods IP addresses.
> `cni.exclusive=false` is critical — it lets Istio's CNI plugin register alongside
> Cilium rather than being blocked by Cilium's default exclusive mode.

```bash
cilium install --version 1.17.0 \
  --set cni.exclusive=false \
  --set operator.replicas=1

cilium status --wait    # wait until all Cilium pods are healthy

kubectl get nodes       # should now show Ready
```

---

## 3) Install Istio ambient mode

### 3.1 Gateway API CRDs

The Gateway API CRDs (`Gateway`, `HTTPRoute`, etc.) are not included in k3s — they
must be installed before Istio's waypoint proxies can work:

```bash
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.2.0/standard-install.yaml

kubectl get crd gateways.gateway.networking.k8s.io
kubectl get crd httproutes.gateway.networking.k8s.io
```

### 3.2 Install Istio

`--set profile=ambient` installs without sidecar containers: `ztunnel` (per-node L4
proxy, mTLS), `istiod` (control plane), and `istio-cni` (alongside Cilium).

```bash
istioctl install -y --set profile=ambient

kubectl -n istio-system get pods
# Expected: istiod, istio-cni-node, ztunnel — all Running.
```

> **mTLS is now active.** From this moment ztunnel encrypts all traffic between
> mesh-enrolled pods with mutual TLS. This is identical to what runs in production.

---

## 4) Install cert-manager

cert-manager automates TLS certificate lifecycle. Locally it issues from a
self-signed `ClusterIssuer`; the Hetzner environment swaps in ACME/Let's Encrypt.

```bash
helm repo add jetstack https://charts.jetstack.io --force-update
helm repo update

helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --create-namespace \
  --version 1.17.0 \
  --set crds.enabled=true

kubectl -n cert-manager rollout status deploy/cert-manager --timeout=180s
```

---

## 5) Install ArgoCD

ArgoCD is the GitOps controller. After this section its pods are Running, but it is
not yet meshed and not yet watching any repository — those are the first steps of
[gitops-rollout.md](gitops-rollout.md).

> **`server.insecure=true`** disables ArgoCD's own TLS listener. Once ArgoCD is
> inside the mesh (in gitops-rollout.md), ztunnel provides mTLS between ArgoCD pods,
> making ArgoCD's built-in TLS redundant. Access from your machine uses
> `kubectl port-forward`, encrypted by the k8s API server's own TLS.

```bash
helm repo add argo https://argoproj.github.io/argo-helm --force-update
helm repo update

helm upgrade --install argocd argo/argo-cd \
  --namespace argocd \
  --create-namespace \
  --version 7.8.0 \
  --set configs.params."server\.insecure"=true \
  --set server.service.type=ClusterIP

kubectl -n argocd rollout status deploy/argocd-server --timeout=180s
kubectl -n argocd rollout status deploy/argocd-repo-server --timeout=180s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=180s
```

### 5.1 Install ArgoCD Image Updater

Image Updater polls a container registry for new digests and commits the updated
tag back to git, closing the automated deploy loop. It is idle locally until the
image-repo parameter is GHCR; installing it now keeps the local platform a faithful
mirror of Hetzner.

```bash
helm upgrade --install argocd-image-updater argo/argocd-image-updater \
  --namespace argocd \
  --version 0.11.0 \
  --set config.argocd.insecure=true

kubectl -n argocd rollout status deploy/argocd-image-updater --timeout=180s
```

---

## Platform Ready — verify before continuing

```bash
kubectl get nodes                      # one Ready node
kubectl -n kube-system get pods        # Cilium
kubectl -n istio-system get pods       # istiod, ztunnel, istio-cni
kubectl -n cert-manager get pods       # cert-manager
kubectl -n argocd get pods             # ArgoCD + Image Updater
```

All pods `Running`/`Completed`, one node `Ready` → Platform Ready.

For path ① (local-registry) also verify the registry is reachable from the host:

```bash
curl -s http://k3d-registry.localhost:5000/v2/_catalog
# Expected: {"repositories":[]}
```

---

**Next — path ① (local-registry + local k3d):** [secrets-load.md](secrets-load.md)  
**Next — path ② (GHCR + local k3d):** [secrets-load.md](secrets-load.md), then [ghcr-pull-create.md](ghcr-pull-create.md) and [overlay-ghcr.md](overlay-ghcr.md), then [gitops-rollout.md](gitops-rollout.md)

---

## Teardown — destroying the environment

Run these commands only when you want to delete the cluster and start over.
Do not run them as part of the normal setup flow.

```bash
k3d cluster delete register-dev
```

For path ① also delete the registry (the cluster delete above does not remove it,
because k3d treats the cluster and registry as separate objects):

```bash
k3d registry delete k3d-registry.localhost
```

To recreate after a teardown, run this guide from §1 (prerequisites are already
installed), then re-run [secrets-load.md](secrets-load.md) §6 and
[gitops-rollout.md](gitops-rollout.md). Because all GitOps state is in git,
ArgoCD redeploys everything automatically.

---

## Security — what differs from Hetzner

| Area | Local k3d | Hetzner |
|---|---|---|
| Secrets at rest | Not available in k3d | k3s `--secrets-encryption` (AES-CBC) |
| Secrets in git | SOPS + age (YubiKey + backup) | Same |
| Network perimeter | Docker bridge network | Hetzner firewall, CIDR-restricted SSH |
| mTLS | Istio ztunnel | Same |
| NetworkPolicy | Cilium | Same |

Everything in the GitOps layer — Helm charts, ArgoCD Applications, Istio policies,
OPA rules, NetworkPolicies — is identical in both environments.

---

## Troubleshooting

> For shared GitOps issues, see
> [GITOPS-OPERATIONS.md — Troubleshooting](../GITOPS-OPERATIONS.md#troubleshooting).

### Node stays NotReady after Cilium install

```bash
cilium status
kubectl -n kube-system logs -l k8s-app=cilium --tail=50
```

### Cannot reach app via localhost:8080

```bash
docker ps | grep k3d-register-dev-serverlb
kubectl -n register get svc
kubectl -n register get pods
kubectl -n register describe pod <pod-name>
```

### Istio mTLS errors after laptop sleep (certificate expired)

ztunnel holds SPIFFE mTLS certificates with a 24h TTL. If the laptop sleeps past
expiry, ztunnel starts rejecting all pod-to-pod connections. Check:

```bash
kubectl -n istio-system logs -l app=ztunnel --since=5m | grep expired
```

Fix: restart ztunnel so it reconnects to istiod and gets fresh certificates.

```bash
kubectl -n istio-system rollout restart daemonset/ztunnel
kubectl -n istio-system rollout status daemonset/ztunnel --timeout=60s
kubectl -n argocd rollout restart deployment/argocd-server deployment/argocd-repo-server
kubectl -n argocd rollout status deployment/argocd-server --timeout=60s
```

### CoreDNS fails to resolve external names after sleep (`server misbehaving`)

CoreDNS forwards external lookups through the host's DNS resolver, which may have
lost state after sleep. Restart CoreDNS to re-read `/etc/resolv.conf`:

```bash
kubectl -n kube-system rollout restart deployment/coredns
kubectl -n kube-system rollout status deployment/coredns --timeout=60s

kubectl delete pod dnstest --ignore-not-found
kubectl run dnstest --rm -i --restart=Never --image=busybox --timeout=15s \
  -- nslookup github.com
```

### Cilium stale `CiliumEndpoint` ownership after sleep

After a laptop sleep/wake Docker may reassign IPs to containers, causing Cilium to
refuse ownership of CEPs with a different embedded `hostIP`:

```bash
kubectl -n kube-system rollout restart daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium --timeout=120s
cilium status
```

### Pod-to-pod connections time out (`HBONE port 15008`)

In Istio ambient mode ztunnel wraps pod-to-pod connections in HBONE on TCP 15008.
If a `default-deny-all` NetworkPolicy exists but no rule allows port 15008
intra-namespace, every pod-to-pod connection silently times out:

```bash
kubectl -n register get networkpolicy allow-hbone-intra-namespace
# If missing, sync the mesh-policy ArgoCD Application:
argocd app sync mesh-policy
```

