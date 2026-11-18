# ── Platform Helm layer — identical for every target ─────────────────────────
#
# The caller gates this whole module on cluster readiness with a module-level
# `depends_on` (see envs/local, envs/hetzner), so no resource here needs its own
# dependency on the cluster. The install order between the releases below is
# enforced by the depends_on chain: Cilium → Envoy Gateway → cert-manager →
# ArgoCD → Image Updater.
#
# Cilium is the CNI in place of flannel, and it replaces kube-proxy as the
# service datapath (ADR-INFRA-018 §5).

locals {
  # The digest of every image the platform charts deploy, as the vendor's
  # registry serves the tag at the chart version named beside it. A chart pin
  # fixes the tag a chart writes, and the digest fixes the content behind that
  # tag (ADR-INFRA-012 §3). Each release refuses a chart version other than the
  # one its digests were read for, so a version bump also updates these.
  image_pins = {
    envoy_gateway = {
      chart = "v1.9.3"
      image = "v1.9.3@sha256:192fc9bdadb6d2462e8cf7bd702ce3dd9648f3310c6038787448a1f509b7cd9f"
    }
    cert_manager = {
      chart           = "v1.21.3"
      controller      = "sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc"
      webhook         = "sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458"
      cainjector      = "sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f"
      startupapicheck = "sha256:1c519d4afca1413d1e4ccd78bdc756184418ab55a34569a3b3de39d32f9974e1"
      acmesolver      = "sha256:c8c1225bb2fe8ab37a330b77f0d8c2ee6a41210fcb54fc07ca606ab9a022b8b7"
    }
    argocd = {
      chart  = "10.10.5"
      argocd = "v3.5.5@sha256:13db7b10db23283b1b36f855046602e18539a8a8204c9f6f039e8896c8897518"
      dex    = "v2.46.0@sha256:933fcd3f523338c847b88ef84a7145fb2fcb7b9917f08418612afeaaa2001777"
      redis  = "8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763"
    }
    argocd_image_updater = {
      chart = "1.3.2"
      image = "v1.3.1@sha256:a578e328e8cbc51badecddea26594247e6d808908d7da8ba127eeb5ac3725f7e"
    }
  }
}

# ── Cilium — CNI ──────────────────────────────────────────────────────────────

resource "helm_release" "cilium" {
  name       = "cilium"
  repository = "https://helm.cilium.io"
  chart      = "cilium"
  version    = var.cilium_version
  namespace  = "kube-system"

  set = [
    # Cilium is the only CNI plugin on the node.
    { name = "cni.exclusive", value = "true" },
    # WireGuard encrypts only traffic between nodes. The cluster has one node,
    # so it encrypts no connection and is not a security control
    # (ADR-INFRA-018 §5).
    { name = "encryption.enabled", value = "true" },
    { name = "encryption.type", value = "wireguard" },
    # Cilium replaces kube-proxy (ADR-INFRA-018 §5).
    { name = "kubeProxyReplacement", value = "true" },
    # Pods use per-packet Service translation. Connect-time translation does not
    # reach pods in a k3d node, and Kata Containers pods need the same setting.
    { name = "socketLB.hostNamespaceOnly", value = "true" },
    # Without kube-proxy, Cilium reaches the API server directly rather than
    # through the kubernetes ClusterIP.
    { name = "k8sServiceHost", value = var.k8s_api_host },
    { name = "k8sServicePort", value = "6443" }, # the k3s API server port
    { name = "bpf.masquerade", value = "true" },
    { name = "operator.replicas", value = "1" }, # single-node — one replica sufficient
  ]
}

# ── Envoy Gateway — edge proxy ────────────────────────────────────────────────

locals {
  # The namespaces Envoy Gateway watches (ADR-INFRA-018 §3, ADR-INFRA-002 §4).
  # Each one has an entry in infra/helm/namespaces/values.yaml. ArgoCD applies
  # that file, and only terraform apply changes this list.
  watched_namespaces = ["register", "opa-system"]
}

# Envoy Gateway's chart writes a Role and a RoleBinding into each namespace it
# watches, so those namespaces exist before the chart installs. The namespaces
# chart, which ArgoCD syncs later, adds their Pod Security labels and
# LimitRanges, as it does for argocd and envoy-gateway-system. The step runs
# again on a new cluster, and it creates only a namespace that is missing, so a
# namespace that exists keeps its labels.
resource "null_resource" "watched_namespaces" {
  triggers = {
    cluster_id = var.cluster_id
    namespaces = join(" ", local.watched_namespaces)
  }

  provisioner "local-exec" {
    environment = { KUBECONFIG = var.kubeconfig_path }
    command     = "for ns in ${self.triggers.namespaces}; do kubectl get namespace \"$ns\" >/dev/null 2>&1 || kubectl create namespace \"$ns\" || exit 1; done"
  }
}

# Gateway Namespace Mode (ADR-INFRA-018 §3): the proxy Deployment for a Gateway
# runs in the Gateway's own namespace. The controller watches only the listed
# namespaces and receives a namespace-scoped Role in each, besides its own.
# opa-system is listed because the controller resolves the OPA Service the
# SecurityPolicies name only in a watched namespace (ADR-INFRA-002 §4).
resource "helm_release" "envoy_gateway" {
  depends_on       = [helm_release.cilium, null_resource.watched_namespaces]
  name             = "eg"
  repository       = "oci://docker.io/envoyproxy" # the vendor's own OCI registry, ADR-INFRA-012 §2
  chart            = "gateway-helm"
  version          = var.envoy_gateway_version # exact pin, ADR-INFRA-012 §3
  namespace        = "envoy-gateway-system"
  create_namespace = true

  lifecycle {
    precondition {
      condition     = var.envoy_gateway_version == local.image_pins.envoy_gateway.chart
      error_message = "local.image_pins.envoy_gateway holds the image digest for chart ${local.image_pins.envoy_gateway.chart}; update it with the chart version."
    }
  }

  values = [yamlencode({
    deployment = {
      envoyGateway = {
        image = {
          repository = "docker.io/envoyproxy/gateway"
          tag        = local.image_pins.envoy_gateway.image
        }
      }
    }
    config = {
      envoyGateway = {
        provider = {
          type = "Kubernetes"
          kubernetes = {
            deploy = { type = "GatewayNamespace" }
            watch  = { type = "Namespaces", namespaces = local.watched_namespaces }
          }
        }
      }
    }
  })]
}

# ── cert-manager — TLS certificate lifecycle ──────────────────────────────────

resource "helm_release" "cert_manager" {
  depends_on       = [helm_release.envoy_gateway]
  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.cert_manager_version
  namespace        = "cert-manager"
  create_namespace = true

  # Install cert-manager's CRDs (Certificate, ClusterIssuer, …) with the chart;
  # otherwise the chart's controllers reference types that do not yet exist.
  set = [
    { name = "crds.enabled", value = "true" },
  ]

  lifecycle {
    precondition {
      condition     = var.cert_manager_version == local.image_pins.cert_manager.chart
      error_message = "local.image_pins.cert_manager holds the image digests for chart ${local.image_pins.cert_manager.chart}; update them with the chart version."
    }
  }

  # The chart renders "<repository>:<tag>@<digest>" and pulls by the digest.
  values = [yamlencode({
    image           = { digest = local.image_pins.cert_manager.controller }
    webhook         = { image = { digest = local.image_pins.cert_manager.webhook } }
    cainjector      = { image = { digest = local.image_pins.cert_manager.cainjector } }
    startupapicheck = { image = { digest = local.image_pins.cert_manager.startupapicheck } }
    acmesolver      = { image = { digest = local.image_pins.cert_manager.acmesolver } }
  })]
}

# ── ArgoCD — GitOps controller ────────────────────────────────────────────────

# After ArgoCD is running, all further cluster state is declared in git and
# applied by ArgoCD — Terraform does not manage application-level resources.
#
# server.insecure = true: ArgoCD's own TLS listener is disabled. Access from the
# operator is via kubectl port-forward, which uses the API server's own TLS.
resource "helm_release" "argocd" {
  depends_on       = [helm_release.cert_manager]
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.argocd_version
  namespace        = "argocd"
  create_namespace = true

  set = [
    { name = "configs.params.server\\.insecure", value = "true" },
    { name = "server.service.type", value = "ClusterIP" },
  ]

  lifecycle {
    precondition {
      condition     = var.argocd_version == local.image_pins.argocd.chart
      error_message = "local.image_pins.argocd holds the image digests for chart ${local.image_pins.argocd.chart}; update them with the chart version."
    }
  }

  values = [yamlencode({
    # The chart writes "<repository>:<tag>", so a tag of "<tag>@<digest>" pulls
    # by the digest.
    global = { image = { tag = local.image_pins.argocd.argocd } }
    dex    = { image = { tag = local.image_pins.argocd.dex } }
    redis  = { image = { tag = local.image_pins.argocd.redis } }
    configs = {
      cm = {
        # ArgoCD assesses no health for an Application resource unless this
        # check is configured. With it, the root Application waits at each sync
        # wave until that wave's Applications are Healthy, so the namespaces
        # carry their Pod Security labels before any workload syncs. The script
        # is the one ArgoCD's operator manual gives for the app-of-apps pattern.
        "resource.customizations.health.argoproj.io_Application" = <<-EOT
          hs = {}
          hs.status = "Progressing"
          hs.message = ""
          if obj.status ~= nil then
            if obj.status.health ~= nil then
              hs.status = obj.status.health.status
              if obj.status.health.message ~= nil then
                hs.message = obj.status.health.message
              end
            end
          end
          return hs
        EOT
      }
    }
  })]
}

# ── ArgoCD Image Updater ──────────────────────────────────────────────────────

# Image Updater polls GHCR for new image digests and commits the updated tag
# back to git. ArgoCD then detects the commit and syncs the cluster. Its
# configuration is the ImageUpdater resource in infra/argocd/apps/. It is only
# active on GHCR image-repo points — a local-registry point leaves it idle.
resource "helm_release" "argocd_image_updater" {
  depends_on = [helm_release.argocd]
  name       = "argocd-image-updater"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argocd-image-updater"
  version    = var.argocd_image_updater_version
  namespace  = "argocd"

  lifecycle {
    precondition {
      condition     = var.argocd_image_updater_version == local.image_pins.argocd_image_updater.chart
      error_message = "local.image_pins.argocd_image_updater holds the image digest for chart ${local.image_pins.argocd_image_updater.chart}; update it with the chart version."
    }
  }

  # The chart writes "<repository>:<tag>", so a tag of "<tag>@<digest>" pulls by
  # the digest.
  set = [
    { name = "image.tag", value = local.image_pins.argocd_image_updater.image },
  ]
}
