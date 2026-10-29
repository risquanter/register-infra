# Create the GHCR pull secret

**Precondition:** Platform Ready (cluster running), a GitHub Personal Access Token (PAT) with `read:packages` scope.  
**Postcondition:** A Kubernetes Secret named `ghcr-pull` exists in the `register` namespace; pods can pull images from `ghcr.io/risquanter`.

This step is for **points 2 and 3 (GHCR image-repo axis)** only. Point 1 (local-registry) skips this doc entirely — the local k3d registry needs no authentication.

> **Why this is needed.** GHCR (GitHub Container Registry) packages are private by
> default. When the cluster tries to pull `ghcr.io/risquanter/register-server` (or
> `irmin-prod`, `frontend`) without a credential, it gets a 403 Denied response and
> the pod fails to start with `ImagePullBackOff`. The `ghcr-pull` Secret holds a
> read-only GitHub PAT that gives the kubelet permission to pull from GHCR.
>
> The `values-ghcr.yaml` overlay (applied via [overlay-ghcr.md](overlay-ghcr.md))
> references this Secret by name in `imagePullSecrets` — so the Secret must exist
> before the `register`, `irmin`, and `frontend` ArgoCD Applications sync.

---

## Create the Secret

```bash
kubectl -n register create secret docker-registry ghcr-pull \
  --docker-server=ghcr.io \
  --docker-username=<github-username> \
  --docker-password=<PAT-with-read:packages>
```

Generate the PAT at: **GitHub → Settings → Developer settings → Personal access tokens**. Scope: `read:packages` only — the cluster only needs to pull, not push.

Verify:

```bash
kubectl -n register get secret ghcr-pull
# Expected: NAME         TYPE                             DATA
#           ghcr-pull    kubernetes.io/dockerconfigjson   1
```

> **Keeping the PAT in git under SOPS.** To use the same SOPS model as the other
> secrets (see [secrets-load.md](secrets-load.md)), render the Secret YAML, encrypt
> the `.dockerconfigjson` value with `sops`, and apply with `sops -d | kubectl apply`
> like the others. The PAT itself is never committed in plaintext.

> **Namespace prerequisite.** The `register` namespace is created by the ArgoCD
> `namespaces` Application. If you are applying this secret before the first
> ArgoCD sync, pre-create the namespace:
> ```bash
> kubectl create namespace register --dry-run=client -o yaml | kubectl apply -f -
> ```

---

**Next:** [overlay-ghcr.md](overlay-ghcr.md) — select the GHCR values overlay in git before the ArgoCD sync.
