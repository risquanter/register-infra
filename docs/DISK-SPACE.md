# Disk space on the development machine

How to see what fills the disk, and how to free it. Each method below names what it removes, what that costs afterwards, and when to use it.

Docker keeps every image, build cache entry, container and volume under one directory, `/var/lib/docker`, on the root filesystem. The register image builds, the register test suites and the local k3d cluster all write there. k3d runs each Kubernetes node as a Docker container, so the node's kubelet measures that same filesystem. The kubelet is the agent on a node that starts its pods.

## What a full disk looks like

| Symptom | Cause |
|---|---|
| Every pod except Cilium's stays `Pending`. `kubectl describe pod` shows `1 node(s) had untolerated taint(s)`, and the node carries `node.kubernetes.io/disk-pressure`. | The filesystem has less free space than the kubelet's eviction threshold. The kubelet marks the node, and the scheduler then places only pods that tolerate the mark. |
| A pod that starts again pulls its image again, and shows `ImagePullBackOff` if the registry is unreachable, while the disk is above 85% used. | The kubelet deleted the images no running container used, to bring use down to 80%. |
| `docker build` or `docker compose up --build` fails with `no space left on device`. | The filesystem is full. |

The k3d node's thresholds come from its kubelet configuration, read with `kubectl get --raw /api/v1/nodes/k3d-register-dev-server-0/proxy/configz`. On k3s v1.36.6 they are:

| Setting | Value | Effect |
|---|---|---|
| `evictionHard` | `nodefs.available: 5%`, `imagefs.available: 5%` | Below 5% free the node gets the `disk-pressure` mark. |
| `evictionPressureTransitionPeriod` | `5m0s` | The mark stays for 5 minutes after space is free again. |
| `imageGCHighThresholdPercent` / `imageGCLowThresholdPercent` | `85` / `80` | Above 85% used, the kubelet deletes images it is not running until use is 80%. |

Keep the disk below 85% used. That stays clear of both.

## Checking space

```bash
df -h /
docker system df
```

`df -h /` prints the size, the space used and the space left on the root filesystem. `docker system df` splits Docker's share into images, containers, local volumes and build cache. Its `RECLAIMABLE` column is what nothing currently uses.

```bash
docker system df -v
docker buildx du --verbose
docker images --format '{{.Repository}}:{{.Tag}}  {{.Size}}'
du -sh ~/.cache/* ~/.local/share/mise ~/.sbt ~/.m2 ~/.ivy2 ~/.npm 2>/dev/null | sort -h
```

`docker system df -v` lists each image, container and volume with its size. `docker buildx du --verbose` lists each build cache entry with its type and when it was last used. A cache entry of type `exec.cachemount` is a cache mount, a directory a Dockerfile `RUN --mount=type=cache` step reuses between builds. register's builds keep sbt's downloaded libraries in one, with the id `register-coursier`. The `du` line measures the caches outside Docker.

## The methods, in the order to try them

| Method | Removes | Afterwards | Use it |
|---|---|---|---|
| 1. Build cache | Build cache no running build uses, cache mounts included | The next build of each image runs every step again and downloads its dependencies again | First, whenever space is short |
| 2. Superseded image tags | Named older versions of images built here | A rollback to a removed version needs a rebuild | After a version bump |
| 3. Dangling images | Untagged images no tagged image is built on | Nothing | With method 2 |
| 4. Stopped containers and leaked test state | Stopped containers, and the containers, networks and volumes a crashed test run left | Nothing, unless a stopped container held work you wanted | After a crashed or interrupted test run |
| 5. The k3d cluster | The cluster's node, the images it pulled, and the local registry | The next apply creates the cluster again | When the node is already marked `disk-pressure` |
| 6. Caches outside Docker | sbt's library cache, old tool versions | The next sbt or Metals run downloads its libraries again | When Docker's share is small |
| 7. All unused images | Every image no container uses, builder images included | Builder images rebuild, which takes up to 40 minutes for Irmin | Last, and only with time to rebuild |

**1. Delete the build cache.**

```bash
docker builder prune -f
```

This removes every build cache entry that no running build uses. It also removes the cache mounts, so the next register build downloads sbt's libraries again. It keeps every tagged image, so `local/graalvm-builder` and `local/irmin-builder` survive and nothing compiles a toolchain again. It usually frees the most of any method. On this machine it has freed between 4.9 GB and 11.4 GB.

A running build's entries are in use and are kept.

`-a` also removes the images BuildKit uses internally to parse Dockerfiles. Those are small and are pulled again on the next build. To keep the most recent cache, give a ceiling instead:

```bash
docker builder prune -f --max-used-space 5GB
```

This removes the least recently used entries until the cache holds 5 GB or less. The 5 GB is an example value. Choose it from what `docker buildx du` shows.

**2. Remove superseded image tags.**

```bash
docker images --format '{{.Repository}}:{{.Tag}}  {{.Size}}' | sort
grep -rn "<repository>:<tag>" ~/projects/register ~/projects/register-infra --exclude-dir=.git --exclude-dir=target --exclude-dir=node_modules
docker rmi <repository>:<tag>
```

The first command lists every tagged image. Look for the same repository at several versions. An older version is superseded only when neither repository still names it, which the `grep` shows: a Helm value in `infra/helm/`, a compose file or a Dockerfile in register. Plan documents name old versions as history and do not count. The third command removes it. `docker rmi` refuses an image a container still uses, and it removes a layer only when no other image shares it.

Only `3.11-p2` of the Irmin images is in use. `docker rmi local/irmin-builder:3.11-p1 local/irmin-prod:3.11-p1` frees 2.7 GB. The Irmin chart in `infra/helm/irmin/` still names `3.11-p1` until it moves to `3.11-p2`.

The application images are the ones most often left at old versions, because every version bump tags a new `local/register-server` and `local/frontend` pair. register's `tests/bats/run-suites.sh` removes every tag of the two except the version in register's `.env`, each time it runs. Without a suite run, the same removal is, from the register checkout:

```bash
v=$(sed -n 's/^APP_VERSION=//p' .env)
docker images --format '{{.Repository}}:{{.Tag}}' | grep -E '^local/(register-server|frontend):' | grep -vxF -e "local/register-server:$v" -e "local/frontend:$v" | xargs -r docker rmi
```

That leaves the other repositories to clean by hand: `local/irmin-*`, `local/graalvm-builder`, base images such as `ghcr.io/graalvm/native-image-community` at two versions, and `rancher/k3s` at a version the cluster no longer runs.

**3. Remove dangling images.**

```bash
docker image prune -f
```

A dangling image is one with no tag, left behind when a rebuild moves the tag to a new image. This removes them. It often frees little, because a dangling image usually shares its layers with the image that replaced it. On this machine 27 dangling images have freed 0 B.

**4. Remove stopped containers and leaked test state.**

```bash
docker container prune -f
```

This removes every container that is not running. A stopped container keeps its writable layer until it is removed.

register's integration and BATS suites create containers, networks and volumes named `register_it_*` for each run. A crashed or interrupted run leaves them behind. They are cleared from the register checkout with:

```bash
docker ps -a --filter name=register_it_ -q | xargs -r docker rm -f; docker network ls --filter name=register_it_ -q | xargs -r docker network rm; docker volume ls --filter name=register_it_ -q | xargs -r docker volume rm
```

This deletes those runs' data. Nothing outside the `register_it_` prefix is touched.

```bash
docker volume prune -f
```

This removes anonymous volumes no container uses. An anonymous volume is one Docker created without a name, for a `VOLUME` line in an image. `-a` also removes named volumes no container uses, and a named volume can hold a database you still want, so look at `docker volume ls` before using `-a`.

**5. Delete and re-create the k3d cluster.**

```bash
terraform -chdir=infra/terraform/envs/local destroy
mise run tf:apply local
```

The destroy deletes the k3d node, the images the node pulled, which live in the node's container, and the local registry with every image pushed to it. The apply creates them again and pulls every platform image again.

Use this when the node already carries `disk-pressure`. Freeing space does not remove the mark for 5 minutes, which is longer than the 300 seconds Terraform's Helm provider waits for a release. A new cluster starts without the mark. After it, push the register images to the registry again.

`kubectl taint node k3d-register-dev-server-0 node.kubernetes.io/disk-pressure-` removes the mark straight away, with the trailing `-` meaning remove. The kubelet sets it again at its next check if free space is still below 5%.

**6. Clear caches outside Docker.**

```bash
mise prune
```

`mise prune` deletes tool versions that no `mise.toml` it has seen still names. The next `mise install` in a repository that names an old version downloads it again.

```bash
rm -rf ~/.cache/coursier
```

`~/.cache/coursier` holds every library sbt and Metals have downloaded, 1.2 GB on this machine. Deleting it costs a full download on the next sbt or Metals start in each project. It is worth doing only when it is large and Docker's share is already small.

**7. Remove every unused image.**

```bash
docker image prune -a -f
```

This removes every image no container is using, tagged or not. That includes `local/irmin-builder`, which compiles the OCaml toolchain and takes 15 to 40 minutes to rebuild, `local/graalvm-builder`, `local/bats-runner`, and every base image, which the next build pulls again. `docker system prune -a` does the same and more: it also removes stopped containers, networks no container uses and all build cache. Use either only when methods 1 to 6 are not enough and you have the time to rebuild.

## When the node is already marked

1. Free space with method 1, and with method 2 if 1 is not enough, until `df -h /` shows less than 85% used.
2. Re-create the cluster with method 5.
3. If an apply was running when the pods stayed `Pending`, the release it was installing is left behind in a failed state. The destroy in step 2 removes it with the cluster. Without the destroy, the next apply stops with `cannot re-use a name that is still in use`.
