# Platform Ready — Hetzner k3s VM (automated, Terraform)

**Precondition:** mise active (see [START-HERE.md § Step 0](../START-HERE.md)), Hetzner Cloud API token, SSH key pair.  
**Postcondition:** Platform Ready on a Hetzner Cloud VM — a single-node k3s cluster with Cilium, Istio ambient, cert-manager, ArgoCD, and ArgoCD Image Updater all Running.

This is the **automated track for Hetzner** (point 3). It provisions a Hetzner Cloud
VM, installs k3s on first boot via cloud-init, then installs the platform layer
via the shared `modules/platform` Helm layer — the same charts, same versions, same
flags as the local tracks.

The Terraform root lives at `infra/terraform/envs/hetzner`.

> **Gate.** Do not provision Hetzner until the local cluster passes end-to-end —
> auth chain, GitOps workflow, and application running. Debugging auth issues on
> a remote VM is strictly worse than debugging them on localhost first.

---

## The platform stack — what Terraform provisions

`terraform apply` builds the cluster from the bottom up in one operation:

1. **Hetzner VM** — a `cpx41` (8 vCPU / 16 GB RAM, Debian 12) VM. cloud-init
   installs k3s on first boot with hardening flags: secrets encryption at rest
   (`--secrets-encryption`), Cilium replacing flannel, Istio handling ingress.
2. **Cilium** — pod networking and NetworkPolicy enforcement via eBPF.
3. **Istio ambient** — per-node mTLS + L7 authorization (four charts: base, cni, ztunnel, istiod; order is fixed — each depends on the previous).
4. **cert-manager** — TLS certificate lifecycle; issues from ACME/Let's Encrypt on Hetzner.
5. **ArgoCD** — the GitOps controller; this is the bootstrap boundary.
6. **ArgoCD Image Updater** — polls GHCR for new digests; idle until GHCR is active.

All resources are idempotent — running `terraform apply` again changes nothing
unless the code has changed.

---

## 0) Toolchain

mise installs terraform and all other workstation CLIs from the committed `mise.toml`:

```bash
# One-time: install mise from its official installer (the only unpinned step).
curl -fsSL https://mise.run | sh
echo 'eval "$(~/.local/bin/mise activate bash)"' >> ~/.bashrc
exec "$SHELL"

cd ~/projects/register-infra
mise trust
mise install   # terraform 1.15.8 + all other pinned tools
```

> **Hetzner Cloud CLI (`hcloud`)** is needed only to create the API token and upload
> the SSH key in §1. It is not managed by mise — install it from
> https://github.com/hetznercloud/cli/releases or `brew install hcloud`.

---

## 1) Hetzner Cloud setup

```bash
# WHAT: create an hcloud CLI context. Stores your API token locally.
# Create a token at: https://console.hetzner.cloud → your project → API Tokens
# SECURITY: read+write scope. Treat this like a root password for your project.
hcloud context create register-dev
# paste the API token when prompted

# WHAT: upload your SSH public key to Hetzner. Terraform references it by name.
# The VM accepts only this key; password auth is disabled.
hcloud ssh-key create --name register-dev-key --public-key-file ~/.ssh/id_ed25519.pub
```

---

## 2) Apply

**Prerequisites — walk this list before the first `terraform apply`:**

- [ ] Toolchain installed (§0): `terraform`, `kubectl`, `age`, `sops`, `argocd` (all via `mise install`)
- [ ] Hetzner API token created and `hcloud context` set (§1)
- [ ] SSH keypair uploaded to Hetzner and matching `~/.ssh/id_ed25519` present locally (§1)
- [ ] Application images pushed to GHCR ([IMAGE-DEPLOY.md](../IMAGE-DEPLOY.md)), or accept that `register`/`frontend` show **Degraded** until they are
- [ ] Local cluster fully verified (gate above)

```bash
cd infra/terraform/envs/hetzner

# WHAT: pass credentials via environment variables — never in .tfvars or CLI flags.
# Environment variables are not stored in shell history and are not committed to git.
export TF_VAR_hcloud_token="<your-hetzner-api-token>"
export TF_VAR_ssh_key_name="register-dev-key"
export TF_VAR_operator_cidr="$(curl -fsSL https://api4.my-ip.io/ip)/32"

# WHAT: init downloads providers, verifying checksums against .terraform.lock.hcl.
terraform init

# WHAT: plan shows what will change without changing anything.
terraform plan -out=tfplan

# WHAT: apply creates all resources. Takes 5–10 minutes.
terraform apply tfplan

# WHAT: set the kubeconfig so kubectl talks to the new cluster.
# SECURITY: kubeconfig.yaml contains cluster credentials. It is in .gitignore.
export KUBECONFIG="$PWD/kubeconfig.yaml"
kubectl get nodes -o wide
kubectl -n argocd get pods    # ArgoCD Running → Platform Ready
```

Alternatively, using the mise tasks:

```bash
export TF_VAR_hcloud_token="<token>"
export TF_VAR_ssh_key_name="register-dev-key"
export TF_VAR_operator_cidr="$(curl -fsSL https://api4.my-ip.io/ip)/32"

mise run tf:init hetzner
mise run tf:plan hetzner
mise run tf:apply hetzner
```

---

## Resource reference

Key security-relevant flags and known fragile spots in `infra/terraform/envs/hetzner/main.tf`.

**Firewall:**
- SSH (22) and k8s API (6443): restricted to `var.operator_cidr` (your IP only).
- HTTPS (443): open (application ingress).
- Update `operator_cidr` with `terraform apply` if your ISP changes your IP — forgetting this locks you out.

**VM + cloud-init (`cloud-init.yaml`):**
- `secrets-encryption: true` — encrypts Kubernetes Secrets at rest.
- k3s installed via `curl | bash` at a pinned version (trusts the download server at provision time).

**Kubeconfig retrieval:**
- `null_resource.kubeconfig` waits 90 seconds then SSHs to copy the kubeconfig.
- `StrictHostKeyChecking=no` for this first connection (acceptable for a freshly provisioned VM).
- If the apply fails at this step, cloud-init may still be running — wait a minute and re-run `terraform apply` (idempotent).

---

## Teardown

```bash
cd infra/terraform/envs/hetzner
terraform destroy

# Remove the local kubeconfig — it is no longer valid.
rm -f kubeconfig.yaml
```

All Hetzner resources (VM, network, firewall) are deleted. The git-tracked infra
(charts, ArgoCD apps, SOPS-encrypted secrets) is unaffected. Recreate by running
`terraform apply` again, then [secrets-load.md](secrets-load.md) and
[gitops-rollout.md](gitops-rollout.md).

---

## Security boundaries

| Boundary | Protection | Accepted risk |
|---|---|---|
| Secrets at rest | k3s `--secrets-encryption` (AES-CBC) | Single-node: node compromise = key compromise. Mitigate with disk encryption. |
| Secrets in git | SOPS + age, two recipients (YubiKey + offline backup) | Loss of both keys = ciphertext unrecoverable. |
| API server access | Hetzner firewall restricts port 6443 to `operator_cidr` | Must update CIDR when ISP changes your IP. |
| SSH access | Key-only auth, firewall-restricted to `operator_cidr` | Direct SSH from operator IP; no bastion host. |
| Pod-to-pod traffic | Istio mTLS (ambient) + NetworkPolicy (Cilium) | — |
| Supply chain | k3s installed via `curl \| bash` | Trusts k3s download server at provision time. |
| First SSH connection | `StrictHostKeyChecking=no` for kubeconfig retrieval | One-time risk during fresh VM provisioning. Pin host key afterward. |

---

## Troubleshooting

**Terraform fails at kubeconfig retrieval:** cloud-init may not finish in 90 seconds
on a loaded VM. Wait 2 minutes and run `terraform apply` again — it is idempotent
and skips completed resources.

**SOPS decryption fails:** see [secrets-load.md § Recovery](secrets-load.md#recovery).

**Locked out — operator IP changed:**

```bash
export TF_VAR_operator_cidr="$(curl -fsSL https://api4.my-ip.io/ip)/32"
terraform plan -out=tfplan && terraform apply tfplan
```

For environment-agnostic troubleshooting (ArgoCD stuck, database crashes), see
[GITOPS-OPERATIONS.md — Troubleshooting](../GITOPS-OPERATIONS.md#troubleshooting).

---

**Next:** [secrets-load.md](secrets-load.md), then [ghcr-pull-create.md](ghcr-pull-create.md) and [overlay-ghcr.md](overlay-ghcr.md) (point 3 uses GHCR).
