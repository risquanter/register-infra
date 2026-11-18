variable "cilium_version" {
  description = "Cilium Helm chart version."
  type        = string
  default     = "1.20.4"
}

variable "envoy_gateway_version" {
  description = "Envoy Gateway Helm chart version (oci://docker.io/envoyproxy/gateway-helm)."
  type        = string
}

variable "kubeconfig_path" {
  description = "Path of the kubeconfig for the cluster, used by kubectl to create the namespaces Envoy Gateway watches."
  type        = string
}

variable "cluster_id" {
  description = "Identifier of the env root's cluster resource. A new cluster creates the namespaces Envoy Gateway watches again."
  type        = string
}

variable "k8s_api_host" {
  description = "Address at which Cilium reaches the Kubernetes API server without kube-proxy."
  type        = string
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
