variable "hcloud_token" {
  description = "Hetzner Cloud API token. Pass via TF_VAR_hcloud_token — never hardcode or commit."
  type        = string
  sensitive   = true
}

variable "ssh_key_name" {
  description = "Name of the SSH key already uploaded to Hetzner Cloud (hcloud ssh-key create)."
  type        = string
}

variable "operator_cidr" {
  description = "Operator egress IP in CIDR notation, e.g. 203.0.113.5/32. Restricts SSH and k8s API firewall rules."
  type        = string
}

variable "hcloud_location" {
  description = "Hetzner datacenter location. eu-central options: nbg1 (Nuremberg), fsn1 (Falkenstein), hel1 (Helsinki)."
  type        = string
  default     = "nbg1"
}

variable "environment" {
  description = "Environment label applied to Hetzner server tags. Used for cost allocation and filtering."
  type        = string
  default     = "dev"
}

# Vendor: K3s project / CNCF — https://github.com/k3s-io/k3s
# Security disclosure: https://github.com/k3s-io/k3s/security/policy
# Pinned: v1.36.6+k3s1 (installed by INSTALL_K3S_VERSION)
# Cooldown elapsed: line 1.36 released 2026-05-06 (≥ 30 days, T1 minor); patch v1.36.6+k3s1 released 2026-11-03 (≥ 14 days, T1 patch)
# Approved: ADR-INFRA-012. Reviewed: 2026-11-17
variable "k3s_version" {
  description = "k3s release tag. Keep within ±1 minor version of your kubectl client."
  type        = string
  default     = "v1.36.6+k3s1"
}

variable "k3s_install_sha256" {
  description = "SHA-256 of install.sh in the k3s repository at the k3s_version tag. Changes with k3s_version: curl -sfL https://raw.githubusercontent.com/k3s-io/k3s/<k3s_version>/install.sh | sha256sum"
  type        = string
  default     = "46177d4c99440b4c0311b67233823a8e8a2fc09693f6c89af1a7161e152fbfad"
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
