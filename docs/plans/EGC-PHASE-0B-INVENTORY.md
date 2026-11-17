# EGC phase 0b — inventory of the cluster before removal

This document records the local cluster as it stood before PLAN-EGC phase 0b
removed it. It belongs to `docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md` §4,
phase 0b. Recorded 2026-11-17T11:10:21Z.

## What was running

| Item | State |
|---|---|
| k3d cluster | `register-dev`: one server node, `rancher/k3s:v1.30.0-k3s1`, and its load balancer `k3d-register-dev-serverlb` (`ghcr.io/k3d-io/k3d-proxy:5.9.0`). Both containers up for 2 days. |
| k3d registry | `k3d-registry.localhost` (`registry:2`), running, not attached to the cluster. Its catalog is empty: `{"repositories":[]}`. |
| Docker volumes | `k3d-register-dev-images`, owned by the cluster. |
| Terraform state | none. `terraform -chdir=infra/terraform/envs/local state list` reports "No state file was found!". The cluster was built by hand, as §4 phase 1 states. |
| ArgoCD Applications | none: "No resources found in argocd namespace." |

## Helm releases

| Release | Namespace | Chart | App version | Installed |
|---|---|---|---|---|
| cilium | kube-system | cilium-1.17.0 | 1.17.0 | 2026-09-25 15:40 CEST |
| cert-manager | cert-manager | cert-manager-v1.17.0 | v1.17.0 | 2026-09-25 16:07 CEST |
| argocd | argocd | argo-cd-7.8.0 | v2.14.1 | 2026-09-25 16:09 CEST |
| argocd-image-updater | argocd | argocd-image-updater-0.11.0 | v0.14.0 | 2026-09-25 16:25 CEST |

Istio has no Helm release. Its CRDs and its `istio-system` pods are present, so
it was installed by another route.

## Namespaces

`kube-system`, `kube-public`, `kube-node-lease`, `default`, `cilium-secrets`,
`istio-system`, `cert-manager`, `infra`, `register`, `argocd`. All 52 days old.

## Custom resource definitions by group

| Group | Definitions |
|---|---|
| `k3s.cattle.io`, `helm.cattle.io` | 4, from k3s |
| `cilium.io` | 11 |
| `gateway.networking.k8s.io` | 5: `gatewayclasses`, `gateways`, `grpcroutes`, `referencegrants`, `httproutes` |
| `*.istio.io` | 14 |
| `cert-manager.io`, `acme.cert-manager.io` | 6 |
| `argoproj.io` | 3 |

## Pods

Running: Cilium (agent, operator, envoy), CoreDNS, metrics-server,
local-path-provisioner, `istio-cni-node` and `ztunnel`.

Not running: every ArgoCD, cert-manager and `istiod` pod. Each Deployment has
one `Pending` pod and many earlier pods in `ContainerStatusUnknown`,
`Init:ContainerStatusUnknown`, `Completed` or `Error`.

No pod exists in `register` or `infra`. The cluster holds no workspace, tree,
Keycloak realm or database content, so removing it loses no data.

## Images on the host

The application images exist on the host's Docker and not in the registry.
Phase 1's registry starts empty, so they are pushed to it again:

`local/register-server:0.24.0`, `local/frontend:0.24.0`,
`local/irmin-prod:3.11-p2`, `local/irmin-prod:3.11-p1`,
`local/irmin-builder:3.11-p2`, `local/irmin-builder:3.11-p1`.

## Removal

Terraform holds no state, so `terraform destroy` has nothing to remove. The
cluster and the registry are removed with k3d. The registry is removed as well,
because `infra/terraform/envs/local/main.tf` creates one under the same name and
`k3d registry create` refuses a name already in use.

```
k3d cluster delete register-dev
k3d registry delete k3d-registry.localhost
docker volume ls --filter name=k3d -q
docker ps -a --filter name=k3d -q
k3d cluster list
```

Expected after removal: the two `docker` lines print nothing, and
`k3d cluster list` prints only its header.

### Result, 2026-11-17

`k3d cluster delete register-dev` removed the cluster, its attached volume and
its kubeconfig entries. It could not remove the network `k3d-register-dev`:
"network k3d-register-dev has active endpoints (name:"k3d-registry.localhost")".
The registry was still attached to it. `k3d registry delete
k3d-registry.localhost` then removed the registry, and
`docker network rm k3d-register-dev` removed the network, which had no
endpoints left.

After removal, `k3d cluster list` and `k3d registry list` print only their
headers, and no container, network or volume whose name contains `k3d`
remains. Phase 0b's done-when holds: no cluster, no k3d container, no
Terraform state.

`infra/terraform/envs/local/` holds a saved plan file, `tfplan`, from before
this plan. Git ignores it (`.gitignore`, line 8). Phase 1 runs
`mise run tf:apply local`, which runs `terraform apply -input=false` with no
plan file, so Terraform plans afresh and does not read the saved one.
