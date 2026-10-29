# Create the local k3d registry

**Precondition:** Docker running, mise active (see [START-HERE.md § Step 0](../START-HERE.md)).  
**Postcondition:** A registry container is running at `k3d-registry.localhost:5000`, reachable from both the host and the k3d cluster node.

This step is for **point 1 (local-registry + local k3d)** only. If your path uses GHCR (points 2 or 3), skip this doc entirely.

Run this step **before** [platform-local-byhand.md](platform-local-byhand.md): the cluster creation command uses `--registry-use k3d-registry.localhost:5000`, which requires the registry to already exist.

> **Why a registry?** The cluster pulls application images the same way in every
> environment — from a registry, with `pullPolicy: IfNotPresent`. For point 1 that
> registry is this k3d-managed container; for points 2 and 3 it is GHCR. Using a
> real registry (rather than side-loading images directly into the node) means the
> image is genuinely "in the registry" from the GitOps engine's point of view — the
> local path mirrors the GHCR pull path exactly. The full build → push → rollout
> loop is in [IMAGE-DEPLOY.md](../IMAGE-DEPLOY.md).

---

```bash
# WHAT: create a k3d-managed registry container, published on host port 5000.
# k3d names it k3d-registry.localhost and configures cluster nodes to resolve that
# name to it automatically via an injected registries config.
k3d registry create registry.localhost --port 5000

# WHAT: add the registry hostname to your host's /etc/hosts so that when you
# run `docker push k3d-registry.localhost:5000/...` on your machine, the name
# resolves to 127.0.0.1 (where the registry container's port 5000 is listening).
# k3d already wired up name resolution inside the cluster nodes; this line does
# the same for your host.
grep -q 'k3d-registry.localhost' /etc/hosts \
  || echo '127.0.0.1 k3d-registry.localhost' | sudo tee -a /etc/hosts
```

Verify the registry is reachable from the host:

```bash
curl -s http://k3d-registry.localhost:5000/v2/_catalog
# Expected: {"repositories":[]}
# The empty list means the registry is running and reachable, with no images
# pushed to it yet. Images appear here after you run the build-and-push step
# in IMAGE-DEPLOY.md.
```

---

**Next:** [platform-local-byhand.md](platform-local-byhand.md) — create the k3d cluster with `--registry-use k3d-registry.localhost:5000` wired in.

**Teardown:** `k3d registry delete k3d-registry.localhost` removes the container and all pushed images.
