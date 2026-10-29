# Select the GHCR image-repo overlay

**Precondition:** Git repo cloned and accessible, points 2 or 3 chosen (GHCR image-repo axis).  
**Postcondition:** `values-ghcr.yaml` is committed and pushed to git for the three application ArgoCD Applications; ArgoCD will sync the GHCR `image.repository` when it runs its first sync.

This step is for **points 2 and 3 (GHCR image-repo axis)** only. Point 1 (local-registry) skips this doc — the committed default is already `values-localreg.yaml`, which is correct for point 1.

Run this step **before** [gitops-rollout.md](gitops-rollout.md): ArgoCD reads the `helm.valueFiles` list from git when it syncs. If the list still references `values-localreg.yaml` when the sync runs, the cluster tries to pull from `k3d-registry.localhost:5000` instead of GHCR and the pods fail with `ImagePullBackOff`.

> **What the overlay controls.** Each of the three application Helm charts
> (`register`, `irmin`, `frontend`) has two values overlay files:
>
> | File | Sets `image.repository` to |
> |---|---|
> | `values-localreg.yaml` | `k3d-registry.localhost:5000/<image>` |
> | `values-ghcr.yaml` | `ghcr.io/risquanter/<image>` (+ `ghcr-pull` imagePullSecret) |
>
> The ArgoCD Application for each chart has a `helm.valueFiles` list:
> ```yaml
> helm:
>   valueFiles:
>     - values.yaml
>     - values-localreg.yaml   # ← this line controls the image-repo axis
> ```
> Change `values-localreg.yaml` to `values-ghcr.yaml` in all three Application
> files. That one-line swap is the entire image-repo axis change.

---

## Make the change

Edit the three ArgoCD Application files. In each file, find the `helm.valueFiles`
list and change `values-localreg.yaml` to `values-ghcr.yaml`:

```bash
# infra/argocd/apps/register.yaml
# infra/argocd/apps/irmin.yaml
# infra/argocd/apps/frontend.yaml

# In each file, the change is:
#   - values-localreg.yaml
#   →
#   - values-ghcr.yaml

sed -i 's/values-localreg\.yaml/values-ghcr.yaml/' \
  infra/argocd/apps/register.yaml \
  infra/argocd/apps/irmin.yaml \
  infra/argocd/apps/frontend.yaml
```

Verify all three files are updated:

```bash
grep 'valueFiles' -A2 infra/argocd/apps/{register,irmin,frontend}.yaml
# Each should show:
#   valueFiles:
#     - values.yaml
#     - values-ghcr.yaml
```

Commit and push — ArgoCD reads from git, so the change must be pushed before the sync:

```bash
git add infra/argocd/apps/register.yaml \
        infra/argocd/apps/irmin.yaml \
        infra/argocd/apps/frontend.yaml
git commit -m "chore: select GHCR image-repo overlay (points 2/3)"
git push
```

---

**To switch back to local-registry:** reverse the `sed` command (`values-ghcr.yaml` → `values-localreg.yaml`), commit, and push.

**Next:** [gitops-rollout.md](gitops-rollout.md) — enroll ArgoCD in the mesh, connect git, and sync the root app.
