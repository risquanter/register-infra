# EGC bring-up log

The steps of a fresh local bring-up that are done by hand, and are held neither in Terraform nor in ArgoCD (PLAN-EGC, EGC-D-11). Each entry gives the exact command, the output that shows it worked, and the phase that added it. Recovery steps give the failure that needed them. Phase 6 writes the tutorials from this record.

Every command runs from the repository root.

## Bring-up

**1. Check the disk (phase 1).**

```bash
df -h /
docker system df
```

`df` shows less than 85% used. A k3d node is a Docker container, so its kubelet measures this filesystem. Below 5% free the node is marked `node.kubernetes.io/disk-pressure` and pods stay `Pending`. Above 85% used the kubelet deletes images it is not running. `docs/DISK-SPACE.md` lists the ways to free space.

**2. Install the toolchain and the providers (phase 1).**

```bash
mise install
mise run tf:init local
```

`mise install` installs the versions `mise.lock` pins. `tf:init` ends with `Terraform has been successfully initialized!` and installs the providers `.terraform.lock.hcl` pins.

**3. Apply (phase 1).**

```bash
mise run tf:apply local
```

Type `yes`. It ends with `Apply complete! Resources: 8 added, 0 changed, 0 destroyed.`: the registry, the cluster, the watched namespaces and five Helm releases.

**4. Check the platform (phase 1).**

```bash
export KUBECONFIG=infra/terraform/envs/local/kubeconfig.yaml
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep -E "KubeProxyReplacement|Encryption"
kubectl -n kube-system wait --for=condition=Ready pod --all --timeout=120s
bats tests/bats/encryption.bats
```

The first prints `KubeProxyReplacement:    True` and `Encryption:              Wireguard`. The second prints `condition met` for every pod. Each kube-system pod reaches the API server through its Service address `10.43.0.1`, so this shows Service translation for pods works. `encryption.bats` passes all four tests.

## Recovery

**Apply stops with `cannot re-use a name that is still in use` (phase 1).** An earlier apply left a Helm release in a failed state, and Terraform's state does not hold it. Remove it, then apply again:

```bash
KUBECONFIG=infra/terraform/envs/local/kubeconfig.yaml helm list -A -a
KUBECONFIG=infra/terraform/envs/local/kubeconfig.yaml helm uninstall <release> -n <namespace>
```

The release to remove is the one with status `failed` or `pending-install`.

**Destroy waits on `helm_release.cilium` until it times out (phase 1).** The destroy removes Cilium first. Without Cilium, no pod reaches the API server, metrics-server stops, and the metrics API becomes unavailable. The namespace `cilium-secrets` then stays `Terminating`, because deleting a namespace needs every API group, and Helm waits for it. `kubectl get ns cilium-secrets -o jsonpath='{.status.conditions}'` shows `stale GroupVersion discovery: metrics.k8s.io/v1beta1`. In a second terminal, while the destroy waits:

```bash
KUBECONFIG=infra/terraform/envs/local/kubeconfig.yaml kubectl delete apiservice v1beta1.metrics.k8s.io
```

The destroy then continues and ends with `Destroy complete!`. If it has already timed out, run the command and the destroy again. To remove the cluster without the destroy:

```bash
k3d cluster delete register-dev
k3d registry delete k3d-registry.localhost
docker network rm k3d-register-dev 2>/dev/null; rm -f infra/terraform/envs/local/kubeconfig.yaml
terraform -chdir=infra/terraform/envs/local state list
terraform -chdir=infra/terraform/envs/local state rm <each address the list printed>
```

`state list` prints nothing at the end.

**Destroy leaves the network `k3d-register-dev` (phase 1).** The registry is attached to the cluster's network, so `k3d cluster delete` keeps the network, and `k3d registry delete` does not remove it. `docker network ls --filter name=k3d` shows it. Remove it before the next apply:

```bash
docker network rm k3d-register-dev
```

**Pods stay `Pending`, and the node carries `node.kubernetes.io/disk-pressure` (phase 1).** The disk fell below 5% free. Free space as `docs/DISK-SPACE.md` describes, then delete and re-create the cluster. The kubelet keeps the mark for 5 minutes after space returns, which is longer than Terraform's Helm releases wait.
