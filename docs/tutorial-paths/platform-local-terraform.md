# Platform Ready — local k3d (automated, Terraform)

**Precondition:** mise active (see [START-HERE.md § Step 0](../START-HERE.md)), Docker running.  
**Postcondition:** Platform Ready — a local k3d cluster with Cilium, Istio ambient, cert-manager, ArgoCD, and ArgoCD Image Updater all Running. For point 1, the local registry is also running.

This is the **automated track** for the local cluster. It reaches the same Platform
Ready state as [platform-local-byhand.md](platform-local-byhand.md) using Terraform
instead of manual commands. No cloud account is needed.

The Terraform root lives at `infra/terraform/envs/local`. It creates the k3d cluster
(wrapping the k3d CLI via `local-exec`) and installs the platform via the shared
`modules/platform` Helm layer — the same charts, same versions, same flags as the
by-hand track.

---

## Apply

```bash
cd infra/terraform/envs/local
terraform init
```

Choose your image-repo axis and run the matching apply:

```bash
# Point 1 — local-registry: create a k3d registry the cluster pulls from.
terraform apply -var create_local_registry=true

# Point 2 — GHCR: no local registry; apps will pull from GHCR.
# terraform apply -var create_local_registry=false
```

Alternatively, using the mise tasks (the same commands CI runs):

```bash
mise run tf:init local
mise run tf:plan local   # review what will change
mise run tf:apply local
```

Set the kubeconfig so kubectl talks to the new cluster:

```bash
export KUBECONFIG="$PWD/kubeconfig.yaml"
kubectl get nodes
kubectl -n argocd get pods    # ArgoCD Running → Platform Ready
```

For point 1, also verify the registry is reachable:

```bash
curl -s http://k3d-registry.localhost:5000/v2/_catalog
# Expected: {"repositories":[]}
```

---

## Teardown

```bash
cd infra/terraform/envs/local
terraform destroy
```

This deletes the k3d cluster and, if created, the local registry. All cluster data is destroyed; the git-tracked infra is unaffected.

---

**Next — point 1 (local-registry):** [secrets-load.md](secrets-load.md)  
**Next — point 2 (GHCR):** [secrets-load.md](secrets-load.md), then [ghcr-pull-create.md](ghcr-pull-create.md) and [overlay-ghcr.md](overlay-ghcr.md)
