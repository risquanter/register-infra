# ── Providers — local k3d env root ───────────────────────────────────────────
#
# This root creates a local k3d (k3s-in-Docker) cluster and an optional local
# image registry by wrapping the k3d CLI in null_resource local-exec
# provisioners (ADR-INFRA-012 forbids community providers, so there is no k3d
# Terraform provider). It then installs the shared platform module.
#
# Every provider is pinned to an exact version (ADR-INFRA-012 §3: mutable tags
# and version ranges are prohibited). The committed .terraform.lock.hcl records
# the matching checksums. Each block carries the ADR-INFRA-012 §6 approval
# record; versions are the newest release that clears the §4 cooldown as of the
# reviewed date.

terraform {
  required_version = ">= 1.10"

  required_providers {
    # Installs the platform Helm charts into the cluster — holds the kubeconfig
    # and applies CRDs/RBAC cluster-wide (ADR-INFRA-012 Tier-1).
    # Vendor: HashiCorp — https://github.com/hashicorp/terraform-provider-helm
    # Security disclosure: https://github.com/hashicorp/terraform-provider-helm/security/policy
    # Cooldown (T1, major + explicit review): major 3 released 2025-06-18, 3.3.0 released 2026-09-02 → adopted 2026-11-17 (76 days)
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    helm = {
      source  = "hashicorp/helm"
      version = "= 3.3.0"
    }
    # Backs the k3d cluster/registry lifecycle (create + destroy provisioners)
    # and the platform module's null_resource.watched_namespaces (creates the
    # namespaces Envoy Gateway watches). The provisioner scripts are authored in
    # this repo; the provider itself is a trivial utility (ADR-INFRA-012 Tier-4).
    # Vendor: HashiCorp — https://github.com/hashicorp/terraform-provider-null
    # Security disclosure: https://github.com/hashicorp/terraform-provider-null/security/policy
    # Cooldown (T4, patch): released 2026-09-10 → adopted 2026-11-17 (68 days)
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    null = {
      source  = "hashicorp/null"
      version = "= 3.3.2"
    }
  }
}
