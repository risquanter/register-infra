# Start Here — bringing up the register platform

This is the map. It explains the two choices you make, the three supported
combinations, and which documents you read for your combination. Every path is
educational; none is "production" versus "learning".

---

## The two choices (two independent axes)

Bringing the platform up involves two decisions that do **not** depend on each
other:

1. **Image repo** — where the application pods pull their container images from:
   - **local-registry** — a k3d-managed registry container on your machine.
   - **GHCR** — GitHub Container Registry (`ghcr.io`), which needs auth.
2. **Cluster** — where Kubernetes runs:
   - **local k3d** — k3s-in-Docker on your machine.
   - **Hetzner** — a single-node k3s VM on a Hetzner Cloud server.

The image-repo axis lives in the GitOps layer (a Helm values overlay, the same
on any cluster — see [IMAGE-DEPLOY.md](IMAGE-DEPLOY.md)). The cluster axis is what
the bootstrap tracks below differ on.

## The three supported combinations (points)

Only three of the four axis combinations are supported and end-to-end tested. The
fourth (local-registry + Hetzner) is excluded — a cloud VM cannot reach a registry
on your laptop.

| Point | Image repo | Cluster | What it exercises |
|---|---|---|---|
| **1** | local-registry | local k3d | The whole stack on your machine, no cloud, no external registry auth. |
| **2** | GHCR | local k3d | GHCR auth (PAT, package visibility, `ghcr-pull` secret) on a cluster you already understand. |
| **3** | GHCR | Hetzner | The full remote path: cloud VM + GHCR. |

## Step 0 — install the toolchain (same for every path)

Before either track, get the command-line tools this repo expects, at the exact
versions it pins. They are all listed in the committed `mise.toml`, and **mise** —
a single-binary tool-version manager — installs the whole set in one step (the
full list and what each tool is for is in [What mise installs, and
why](#what-mise-installs-and-why) just below). This is shared setup, not part of a
track: both the by-hand track and the automated track start here.

Install and activate mise:

```bash
# Install mise once, from its own installer (the only unpinned step).
curl -fsSL https://mise.run | sh

# Add mise activation to your shell so the pinned tools take over inside this repo.
echo 'eval "$(~/.local/bin/mise activate bash)"' >> ~/.bashrc
```

Open a new terminal so the activation takes effect, then install the toolchain (or, to activate in your current shell without opening a new one, run source ~/.bashrc):

```bash
cd <path-to>/register-infra   # the repo root, where mise.toml lives
mise trust                    # approve running this repo's mise.toml
mise install                  # download + checksum-verify every pinned tool
```

### What mise installs, and why

mise installs three groups of tools, every one pinned to an exact version in
`mise.toml`. Docker is the single exception — you install it yourself (it is what
k3d runs the cluster inside of), and mise does not manage it.

**Cluster and platform CLIs** — create the cluster and install the platform layer
on it:

- **kubectl** — the Kubernetes client; every interaction with the cluster goes through it.
- **k3d** — runs k3s (a lightweight Kubernetes) inside Docker, which is how the local cluster exists on your machine.
- **helm** — the Kubernetes package manager; installs charts such as cert-manager and ArgoCD.
- **cilium** — the Cilium CLI; installs the CNI (Container Network Interface — the plugin that gives pods their networking) and its NetworkPolicies.
- **istioctl** — installs and manages the Istio service mesh (a layer that adds mutual-TLS between pods and application-layer traffic policy).
- **argocd** — the ArgoCD CLI; used during bootstrap to log in, rotate the admin password, and connect the git repository.
- **terraform** — the infrastructure-as-code tool; used only by the automated track to create the cluster and platform.

**Secrets CLIs** — encrypt and decrypt the repository's secret files, covered in
[tutorial-paths/secrets-load.md](tutorial-paths/secrets-load.md):

- **sops** — encrypts and decrypts the secret files.
- **age** — the encryption backend that sops uses.
- **age-plugin-yubikey** — lets a YubiKey (a hardware security key) act as an age/sops recipient, so decryption needs the physical key.

**Test and policy tools** — run the regression suite, covered in
[TESTING.md](TESTING.md):

- **conftest** — checks the YAML/JSON manifests against policy rules before they reach the cluster (suite Phase 1).
- **opa** — the policy engine; runs the authorization-policy unit tests (Phase 2).
- **trivy** — scans the manifests and the live cluster for security misconfigurations (Phase 3).
- **bats** — the test runner for the live-cluster checks (Phase 4).
- **yq** — a command-line YAML processor used by provisioning scripts and the tests.

**Why pin them, and why mise does it.** A pinned version is one exact version (for
example `kubectl 1.31.0`), not "whatever is newest the day you install." The
per-tool `curl ... | bash` installers that mise replaces fetch a moving target, so
two machines — or your machine and CI — can silently end up on different versions
and behave differently. mise instead reads the exact version of each tool from the
committed `mise.toml`, downloads it from that tool's own vendor, and checks the
download against the checksum recorded in `mise.lock`. The effect is that everyone
gets the identical toolchain, and a tampered or substituted download is rejected
rather than installed. [tutorial-paths/platform-local-byhand.md](tutorial-paths/platform-local-byhand.md)
maps these tools to the by-hand bring-up steps; [ADR-INFRA-017](adr/ADR-INFRA-017.md) and
[ADR-INFRA-012](adr/ADR-INFRA-012.md) record the full rationale.

### What if some tools are already installed — wrong versions, or missing?

You do not need to check them by hand. `mise install` compares what is installed
against `mise.toml` and reconciles: it downloads anything missing or at the wrong
version, leaves anything already correct untouched, and never deletes or changes a
system-wide copy you installed yourself. mise keeps its own versions in its own
directory; once activated, the pinned version is the one you get inside this repo.

To confirm this repo is actually using the pinned tools:

```bash
mise doctor           # warns if mise is NOT activated in this shell
mise current          # the version this repo requires for each tool
mise which kubectl    # the exact binary `kubectl` resolves to
```

`mise which kubectl` should print a path under `~/.local/share/mise/`. If a plain
`which kubectl` instead prints something like `/usr/local/bin/kubectl`, mise is
not active in that shell and a tool you installed earlier is shadowing the pinned
one. Fix it by opening a new terminal (activation runs on shell start), or run the
one command through mise, for example `mise exec -- kubectl version`.

## The two bootstrap tracks

You reach a running cluster + platform one of two ways. Both end at the same
tool-agnostic state, **Platform Ready**, after which every path is identical.

- **By-hand track** — [tutorial-paths/platform-local-byhand.md](tutorial-paths/platform-local-byhand.md):
  you create a local k3d cluster and install the platform (Cilium, Istio, cert-manager,
  ArgoCD) by typing the commands. This is the "learn each component by installing
  it" path. Local cluster only (points 1 and 2).
- **Automated track** — Terraform; two env roots:
  [tutorial-paths/platform-local-terraform.md](tutorial-paths/platform-local-terraform.md)
  for `envs/local` (points 1 and 2) and
  [tutorial-paths/platform-hetzner-terraform.md](tutorial-paths/platform-hetzner-terraform.md)
  for `envs/hetzner` (point 3).

> Both tracks assume **Step 0** above is done: the pinned toolchain is installed
> and mise is active. The tracks differ only in how they build the cluster and
> platform, not in the tools they use.

## The pipeline (where the tracks meet)

```
choose a point
      │
      ▼
get a cluster + platform  ──►  Platform Ready  ──►  load secrets  ──►  GitOps rollout  ──►  deploy images
   (differs by track)          (shared cut-off)      (shared)          (shared)            (shared; image-repo axis)
```

After Platform Ready, every path runs the same steps in the same order:
load secrets ([tutorial-paths/secrets-load.md](tutorial-paths/secrets-load.md)), run the GitOps
rollout ([tutorial-paths/gitops-rollout.md](tutorial-paths/gitops-rollout.md)), then deploy images
([IMAGE-DEPLOY.md](IMAGE-DEPLOY.md)). GHCR paths also add a credentials step and an overlay
selection step before the rollout — those appear in the reading paths below. The paths differ
only in how they reach Platform Ready and which image-repo axis steps they include.

---

## Reading paths

Do **Step 0** first — the toolchain install is the same for every path. Then find
the entry that matches the two choices you made and read its step-docs in order.

**① By-hand · local-registry + local k3d (point 1)**

1. [tutorial-paths/registry-local-create.md](tutorial-paths/registry-local-create.md)
2. [tutorial-paths/platform-local-byhand.md](tutorial-paths/platform-local-byhand.md) → Platform Ready
3. [tutorial-paths/secrets-load.md](tutorial-paths/secrets-load.md)
4. [tutorial-paths/gitops-rollout.md](tutorial-paths/gitops-rollout.md)
5. [IMAGE-DEPLOY.md](IMAGE-DEPLOY.md) *(local-registry section)*

**② By-hand · GHCR + local k3d (point 2)**

1. [tutorial-paths/platform-local-byhand.md](tutorial-paths/platform-local-byhand.md) → Platform Ready
2. [tutorial-paths/secrets-load.md](tutorial-paths/secrets-load.md)
3. [tutorial-paths/ghcr-pull-create.md](tutorial-paths/ghcr-pull-create.md)
4. [tutorial-paths/overlay-ghcr.md](tutorial-paths/overlay-ghcr.md)
5. [tutorial-paths/gitops-rollout.md](tutorial-paths/gitops-rollout.md)
6. [IMAGE-DEPLOY.md](IMAGE-DEPLOY.md) *(GHCR section)*

**③ Automated · local-registry + local k3d (point 1)**

1. [tutorial-paths/platform-local-terraform.md](tutorial-paths/platform-local-terraform.md) (`create_local_registry=true`) → Platform Ready
2. [tutorial-paths/secrets-load.md](tutorial-paths/secrets-load.md)
3. [tutorial-paths/gitops-rollout.md](tutorial-paths/gitops-rollout.md)
4. [IMAGE-DEPLOY.md](IMAGE-DEPLOY.md) *(local-registry section)*

**④ Automated · GHCR + local k3d (point 2)**

1. [tutorial-paths/platform-local-terraform.md](tutorial-paths/platform-local-terraform.md) (`create_local_registry=false`) → Platform Ready
2. [tutorial-paths/secrets-load.md](tutorial-paths/secrets-load.md)
3. [tutorial-paths/ghcr-pull-create.md](tutorial-paths/ghcr-pull-create.md)
4. [tutorial-paths/overlay-ghcr.md](tutorial-paths/overlay-ghcr.md)
5. [tutorial-paths/gitops-rollout.md](tutorial-paths/gitops-rollout.md)
6. [IMAGE-DEPLOY.md](IMAGE-DEPLOY.md) *(GHCR section)*

**⑤ Automated · GHCR + Hetzner (point 3)**

1. [tutorial-paths/platform-hetzner-terraform.md](tutorial-paths/platform-hetzner-terraform.md) → Platform Ready
2. [tutorial-paths/secrets-load.md](tutorial-paths/secrets-load.md)
3. [tutorial-paths/ghcr-pull-create.md](tutorial-paths/ghcr-pull-create.md)
4. [tutorial-paths/overlay-ghcr.md](tutorial-paths/overlay-ghcr.md)
5. [tutorial-paths/gitops-rollout.md](tutorial-paths/gitops-rollout.md)
6. [IMAGE-DEPLOY.md](IMAGE-DEPLOY.md) *(GHCR section)*

---

## Reference (consult as needed, not a path)

| Document | What it is |
|---|---|
| [GITOPS-OPERATIONS.md](GITOPS-OPERATIONS.md) | Platform component concepts (what each layer is and why), day-2 GitOps workflow, repo layout, glossary |
| [TESTING.md](TESTING.md) | The regression pipeline and the by-hand validation toolbox |
| [SECURITY-FLOW.md](SECURITY-FLOW.md) | How a request is authenticated and authorized |
| [SOPS-YUBIKEY-MODEL.md](SOPS-YUBIKEY-MODEL.md) | The two-recipient SOPS/YubiKey secret model |
| [THREAT-CATALOG.md](THREAT-CATALOG.md) | Security audit findings |
| [adr/](adr/) | Architecture Decision Records |
| [archive/](archive/) | Superseded guides kept for reference (bare-k3s manual install, earlier image-deploy notes) |
