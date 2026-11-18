# Platform module — target-independent Helm layer.
#
# This module installs the same platform stack (Cilium, Envoy Gateway,
# cert-manager, ArgoCD, ArgoCD Image Updater) into whatever cluster the calling
# env root has already created and pointed the helm provider at. It creates no
# cluster and holds no cloud credentials — the env roots (envs/local,
# envs/hetzner) own cluster creation and configure the helm provider. Before
# Envoy Gateway it creates the namespaces that chart watches, with kubectl and
# the env root's kubeconfig.
#
# The helm provider is configured in the env root and inherited here as the
# default provider. Exact version pinning and the ADR-INFRA-012 §6 approval
# records for the helm and null providers live in each env root's versions.tf.

terraform {
  required_version = ">= 1.10"

  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "= 3.3.0"
    }
    null = {
      source  = "hashicorp/null"
      version = "= 3.3.2"
    }
  }
}
