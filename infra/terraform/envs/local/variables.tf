variable "cluster_name" {
  description = "k3d cluster name. Becomes the Docker container name prefix and the kubeconfig context."
  type        = string
  default     = "register-dev"
}

# Vendor: K3s project / CNCF — https://github.com/k3s-io/k3s
# Security disclosure: https://github.com/k3s-io/k3s/security/policy
# Pinned: rancher/k3s:v1.36.6-k3s1, multi-architecture index digest
# Cooldown elapsed: line 1.36 released 2026-05-06 (≥ 30 days, T1 minor); patch v1.36.6+k3s1 released 2026-11-03 (≥ 14 days, T1 patch)
# Approved: ADR-INFRA-012. Reviewed: 2026-11-17
variable "k3d_image" {
  description = "k3s image k3d runs, pinned to match the Hetzner k3s version. Note the tag form: k3s '+' becomes '-' here (v1.36.6+k3s1 → rancher/k3s:v1.36.6-k3s1)."
  type        = string
  default     = "rancher/k3s:v1.36.6-k3s1@sha256:88d3fac10eb4a429d3c5275f4868fe4b13620f6bbca5bdb5dca0627ac76ae2a0"
}

# ── Image-repo axis (local target) ────────────────────────────────────────────
# create_local_registry selects the image-repo axis for a local cluster:
#   true  → point 1 (local-registry): a k3d-managed registry is created and the
#           cluster nodes are wired to it; apps use the values-localreg overlay.
#   false → point 2 (GHCR): no local registry; apps pull from GHCR via the
#           values-ghcr overlay and the ghcr-pull secret.
# The axis is independent of the cluster.
variable "create_local_registry" {
  description = "Create a k3d-managed local image registry (point 1). Set false to pull from GHCR instead (point 2)."
  type        = bool
  default     = true
}

variable "registry_name" {
  description = "k3d registry name. k3d prefixes the container/host name with 'k3d-' → k3d-registry.localhost."
  type        = string
  default     = "registry.localhost"
}

variable "registry_port" {
  description = "Host port the local registry publishes on. Overlays reference k3d-registry.localhost:<port>."
  type        = number
  default     = 5000
}

# ── Platform chart versions (passed through to the platform module) ───────────

variable "cilium_version" {
  description = "Cilium Helm chart version."
  type        = string
  default     = "1.20.4"
}

# Vendor: Envoy proxy / CNCF — https://github.com/envoyproxy/gateway
# Security disclosure: SECURITY.md — envoy-gateway-security@googlegroups.com
# Pinned: v1.9.3 (chart oci://docker.io/envoyproxy/gateway-helm)
# Cooldown elapsed: line 1.9 released 2026-08-15 (≥ 30 days, T1 minor); patch 1.9.3 released 2026-10-26 (≥ 14 days, T1 patch)
# Approved: ADR-INFRA-012. Reviewed: 2026-11-17
variable "envoy_gateway_version" {
  description = "Envoy Gateway Helm chart version."
  type        = string
  default     = "v1.9.3"
}

variable "cert_manager_version" {
  description = "cert-manager Helm chart version."
  type        = string
  default     = "v1.21.3"
}

variable "argocd_version" {
  description = "ArgoCD Helm chart version (argo/argo-cd)."
  type        = string
  default     = "10.10.5"
}

variable "argocd_image_updater_version" {
  description = "ArgoCD Image Updater Helm chart version."
  type        = string
  default     = "1.3.2"
}
