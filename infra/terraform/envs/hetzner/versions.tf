# ── Providers — Hetzner env root ─────────────────────────────────────────────
#
# This root provisions a Hetzner Cloud VM running k3s (via cloud-init), retrieves
# its kubeconfig over SSH, then installs the shared platform module.
#
# Every provider is pinned to an exact version (ADR-INFRA-012 §3: mutable tags
# and version ranges are prohibited). The committed .terraform.lock.hcl records
# the matching checksums. Each block carries the ADR-INFRA-012 §6 approval
# record; versions are the newest release that clears the §4 cooldown as of the
# reviewed date.

terraform {
  required_version = ">= 1.10"

  required_providers {
    # Creates the Hetzner Cloud VM, network, and firewall — holds the cloud API
    # token, so a compromised build has full project reach (ADR-INFRA-012 Tier-1).
    # Vendor: Hetzner Cloud GmbH — https://github.com/hetznercloud/terraform-provider-hcloud
    # Security disclosure: https://github.com/hetznercloud/terraform-provider-hcloud/security/policy
    # Cooldown (T1, minor): line 1.70 released 2026-10-05 (≥ 30 days), 1.70.2 released 2026-10-26 (≥ 14 days) → adopted 2026-11-17
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    hcloud = {
      source  = "hetznercloud/hcloud"
      version = "= 1.70.2"
    }
    # Installs the platform Helm charts into the cluster — holds the kubeconfig and
    # applies CRDs/RBAC cluster-wide (ADR-INFRA-012 Tier-1).
    # Vendor: HashiCorp — https://github.com/hashicorp/terraform-provider-helm
    # Security disclosure: https://github.com/hashicorp/terraform-provider-helm/security/policy
    # Cooldown (T1, major + explicit review): major 3 released 2025-06-18, 3.3.0 released 2026-09-02 → adopted 2026-11-17 (76 days)
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    helm = {
      source  = "hashicorp/helm"
      version = "= 3.3.0"
    }
    # Renders the cloud-init template with dynamic values (k3s version). Handles no
    # credentials and touches nothing on the cluster (ADR-INFRA-012 Tier-4).
    # Vendor: HashiCorp — https://github.com/hashicorp/terraform-provider-cloudinit
    # Security disclosure: https://github.com/hashicorp/terraform-provider-cloudinit/security/policy
    # Cooldown (T4, patch): released 2026-09-11 → adopted 2026-11-17 (67 days)
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    cloudinit = {
      source  = "hashicorp/cloudinit"
      version = "= 2.4.1"
    }
    # Backs null_resource.kubeconfig (retrieves the kubeconfig over SSH) and the
    # platform module's null_resource.watched_namespaces (creates the namespaces
    # Envoy Gateway watches). The provisioner scripts are authored in this repo;
    # the provider itself is a trivial utility (ADR-INFRA-012 Tier-4).
    # Vendor: HashiCorp — https://github.com/hashicorp/terraform-provider-null
    # Security disclosure: https://github.com/hashicorp/terraform-provider-null/security/policy
    # Cooldown (T4, patch): released 2026-09-10 → adopted 2026-11-17 (68 days)
    # Approved: ADR-INFRA-012. Reviewed: 2026-11-17
    null = {
      source  = "hashicorp/null"
      version = "= 3.3.2"
    }
  }

  # Remote state keeps the state file off operator laptops and enables team use.
  # Uncomment and configure when a second operator is added.
  # backend "s3" {
  #   bucket = "register-tf-state"
  #   key    = "k3s/terraform.tfstate"
  #   region = "eu-central-1"   # or an S3-compatible EU endpoint
  # }
}
