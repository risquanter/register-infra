# Review coverage — main

```
COVERAGE  tier=routine  scope=open changes on main (git diff HEAD, the untracked
          files beside them; File scope source 2), reviewed against
          docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md phase 1; commit 7f42ed8's two
          deletions checked against §3.5 and §3.9
read-in-full:
  .claude/skills/infra-adr-constraints/SKILL.md
  .claude/skills/infra-dev/SKILL.md
  .claude/skills/infra-security-review/SKILL.md
  .gitignore
  docs/TODO.md (the changed entry and its section)
  docs/adr/ADR-INFRA-012.md (the changed §4 and §7)
  docs/archive/plans/ARCHIVE-PLAN-WSS-WORKSPACE-SEPARATION.md (the diff)
  docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md (§1–§3.7, §3.9 encryption.bats, §3.10, §3.13–§10)
  docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER-INVENTORY.md
  docs/plans/PLAN-TLS-TRANSPORT-SECURITY.md (§4.6 hunk)
  docs/plans/EGC-BRINGUP-LOG.md
  docs/DISK-SPACE.md
  infra/argocd/apps/register.yaml
  infra/argocd/apps/image-updater.yaml
  infra/helm/namespaces/Chart.yaml
  infra/helm/namespaces/templates/namespaces.yaml
  infra/helm/namespaces/values.yaml
  infra/terraform/envs/hetzner/{cloud-init.yaml,main.tf,variables.tf,versions.tf,.terraform.lock.hcl}
  infra/terraform/envs/local/{main.tf,variables.tf,versions.tf,.terraform.lock.hcl}
  infra/terraform/modules/platform/{main.tf,variables.tf,versions.tf}
  mise.toml, mise.lock (diff)
  tests/bats/encryption.bats
  infra/terraform/envs/local/terraform.tfstate.1794924138.backup — not read; git check-ignore
    confirms .gitignore:9 ignores it
discharged:
  1 plan conformance — 1 finding (inventory) — §3.3 Cilium block = modules/platform/main.tf:14-37;
    §3.5 release + null_resource = main.tf:41-91; §3.13 pins = envs/*/variables.tf, versions.tf,
    mise.toml:33-37,76-80; §3.9 encryption.bats verbatim; §3.13 ImageUpdater verbatim;
    plan items of the phase 1 row all present
  2 family search — discharged: none, the repository defines no types (review-protocol,
    register-infra column)
  3 mechanical bug scan — 2 findings — modules/platform/main.tf:52 (loop exit status);
    tests/bats/encryption.bats:28-29 (negation and command substitution discard status);
    namespaces chart renders (helm template, helm lint pass)
  4 convention conformance — PASS after 3 boyscout comment edits — envs/hetzner/versions.tf:46,
    envs/local/versions.tf:28, envs/local/main.tf:7
  5 test presence — 1 finding (shared with 3) — encryption.bats 1.3; static tier PASS;
    encryption.bats PASS on the live cluster
  6 drive-by changes — 1 finding — docs/archive/plans/ARCHIVE-PLAN-WSS-WORKSPACE-SEPARATION.md
  7 boyscout pass — 3 comment edits made; no further finding
  8 terminology (name level) — 4 terminology notes — docs/GITOPS-OPERATIONS.md glossary rows
    DaemonSet, Service mesh, mTLS, HBONE; PLAN-EGC §9 does not name them
escalated:
  infra/terraform/modules/platform/main.tf:41-53 — null_resource.watched_namespaces re-runs only
    when the namespace list changes, not when the cluster is re-created, and has no destroy step
    (resource lifecycle) → complex
  infra/terraform/modules/platform/main.tf:41-91 + infra/helm/namespaces/values.yaml — the watch
    list and the namespaces it names are written in two files (value coupling two files) → complex
  infra/terraform/modules/platform/main.tf:52 — shell command built by interpolating
    var.kubeconfig_path unquoted (string handed to a shell) → security
  infra/terraform/modules/platform/main.tf:21-36 — Cilium datapath and WireGuard settings,
    socketLB.hostNamespaceOnly (crypto, network) → security
  envs/*/versions.tf, envs/*/.terraform.lock.hcl, envs/*/variables.tf, modules/platform/*,
    mise.toml, mise.lock — every changed pin and approval record (pinned versions, providers,
    tool pins) → security
  infra/helm/namespaces/values.yaml — Pod Security labels of opa-system and envoy-gateway-system
    (namespace Pod Security label) → security
  infra/argocd/apps/image-updater.yaml — pullSecret reference and git write-back (credential
    reference) → security
```

```
COVERAGE  tier=security  scope=open changes on main (git diff HEAD, the untracked files beside
          them; File scope source 2), against docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md
          phase 1; consumes the routine entry above
read-in-full:
  CLAUDE.md, .claude/protocol/approved (token: PLAN-EGC)
  .claude/skills/{infra-adr-constraints,infra-dev,infra-security-review,infra-code-quality-review,
    infra-requesting-review,infra-working-protocol}/SKILL.md
  .gitignore
  docs/adr/ADR-INFRA-012.md
  docs/GITOPS-OPERATIONS.md (glossary in full)
  docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md (§1–§3.7, §3.9 encryption.bats, §3.10 run-suites.sh,
    §3.13–§10)
  docs/plans/EGC-BRINGUP-LOG.md
  docs/reviews/REVIEW-main.md
  docs/THREAT-CATALOG.md (M2, M5, L2, summary)
  infra/argocd/apps/{register,image-updater,namespaces}.yaml
  infra/helm/namespaces/{Chart.yaml,values.yaml,templates/namespaces.yaml}
  infra/terraform/envs/hetzner/{cloud-init.yaml,main.tf,variables.tf,versions.tf,.terraform.lock.hcl}
  infra/terraform/envs/local/{main.tf,variables.tf,versions.tf,.terraform.lock.hcl}
  infra/terraform/modules/platform/{main.tf,variables.tf,versions.tf}
  mise.toml (diff), mise.lock (diff; kubectl and argocd blocks)
  tests/bats/encryption.bats, tests/bats/run-suites.sh
  docs/DISK-SPACE.md, docs/TODO.md, PLAN-TLS §4.6 hunk, ARCHIVE-PLAN-WSS diff — scanned for
    credentials and commands only
  infra/terraform/envs/local/terraform.tfstate.1794924138.backup — not read; git check-ignore
    confirms .gitignore:9 ignores it
discharged:
  0 corpus — infra-security-review S1–S13, ADR-INFRA-012, THREAT-CATALOG read
  1 project checklist — 5 findings — S5 image pins: live pod images (cert-manager, argocd, dex,
    redis, image-updater, envoy-gateway by tag; cilium by digest); S5 cooldowns: every date in
    PLAN-EGC §3.13 matches the vendor's GitHub release date (gh api releases); k3s digest matches
    hub.docker.com and the running node; mise.lock URLs are vendor hosts with checksums;
    S6: opa chart deployment.yaml:29-65 and envoy-gateway controller pod meet restricted (live);
    cert-manager namespace unlabelled (live); S3/S9: cilium-config bpf-lb-sock-hostns-only=true,
    enable-wireguard=true, KubeProxyReplacement True (live); S4: no credential in any file in scope,
    kubeconfig.yaml 0600 and ignored (.gitignore:12)
  2 input boundaries — 1 finding (defence in depth) — modules/platform/main.tf:58; edge request
    values: none in phase 1
  3 authn/authz/tenancy — discharged: none beyond S1/S2 (register-infra column); no edge resource
    in phase 1
  4 web API — discharged: none (register-infra column)
  5 SPA — discharged: none (register-infra column)
  6 distributed/async — discharged: none (register-infra column)
  7 secrets/logging — 1 finding — image-updater.yaml:26-29 write-back credential; pullSecret is a
    reference to argocd/ghcr-image-updater; no access log or decision log in phase 1
  8 containers/pipeline — 2 findings — cloud-init.yaml:35 installer; namespaces chart vs ArgoCD
    Application health (argocd-cm has no argoproj.io_Application health key, live); Envoy Gateway
    Roles in register and opa-system read live
  9 supply chain — 1 finding (shared with 1) — ADR-INFRA-012 §3 vs chart-embedded images
  10 inline verification — every finding re-derived; encryption.bats PASS on the live cluster
escalated:
  infra/argocd/apps/*.yaml sync waves — child Application health is not assessed, so waves 0–4
    do not wait for each other (ordering across resources) → complex
```

```
COVERAGE  tier=complex  scope=open changes on main (File scope source 2), narrowed to the routine
          entry's two complex escalations (modules/platform/main.tf:41-91 lifecycle; watch list
          coupled to infra/helm/namespaces/values.yaml), the two items from the user's approval of
          the routine findings (kyverno entry phase placement; opa-system LimitRange vs platform
          destinations), and the security entry's escalation (sync waves, ordering across resources)
read-in-full:
  CLAUDE.md, ~/.claude/CLAUDE.md, the six infra skills, review-protocol, code-review-complex
  infra/terraform/modules/platform/{main.tf,variables.tf,versions.tf}
  infra/terraform/envs/local/main.tf, infra/terraform/envs/hetzner/main.tf
  infra/helm/namespaces/{Chart.yaml,values.yaml,templates/namespaces.yaml,templates/limitrange.yaml}
  infra/argocd/apps/{namespaces,root,kyverno}.yaml, infra/argocd/projects/platform.yaml
  docs/adr/ADR-INFRA-001.md (§2 to end), ADR-INFRA-002.md (§4 to end), ADR-INFRA-003.md,
    ADR-INFRA-018.md (§3 to §5, Implementation)
  docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md (§1, §2, §3.4–§3.7, §3.9 pod-security.bats, §4,
    EGC-D-11, EGC-D-13, §8, §9), its -INVENTORY.md, EGC-BRINGUP-LOG.md
  docs/GITOPS-OPERATIONS.md (glossary), tests/bats/pod-security.bats (groups 5 and 6)
  grep for opa-system and the watch list over infra/ tests/ scripts/ .github/: main.tf:45,
    values.yaml:32 are the only writers today; phase 2 adds apps/opa.yaml, projects/platform.yaml,
    k8s/gateway/referencegrant.yaml, k8s/network-policy/opa-system.yaml, the SecurityPolicy backends
discharged:
  1 adversarial line scan — 1 finding — main.tf:58 kubectl apply of a bare Namespace over one
    ArgoCD labelled (client-side three-way merge drops the labels); || exit 1 present at main.tf:58
  2 removed-behaviour audit — 1 finding — CreateNamespace=false (apps/namespaces.yaml:10-11) no
    longer holds back an app whose namespace the namespaces chart has not labelled, for register and
    opa-system, because main.tf:52-60 creates them first
  3 cross-module tracing — 2 findings — watch list main.tf:45 vs values.yaml:14,32 (applied by
    Terraform, the rest by ArgoCD); namespaces chart LimitRange in opa-system vs platform.yaml:28-47
    (no opa-system destination until phase 2)
  4 state and interleaving — 1 finding (shared with 2) — argocd-cm has no
    resource.customizations.health.argoproj.io_Application (live), so root's waves do not wait for
    the namespaces Application; only appproject/default exists live, no Application has synced
  5 invariant reconstruction — 1 finding — null_resource triggers = {namespaces} only (terraform
    state show); null_resource.cluster replacement does not re-run it. Destroy: no destroy step is
    correct; nothing orders it against helm_release.cilium, so a delete-namespace step could hang
    on the same stale metrics.k8s.io discovery; a full destroy removes the cluster or VM
  6 design altitude — discharged: the if/else check is none (no Scala); findings above carry options
  7 terminology (meaning level) — PASS — "Envoy" row covered by PLAN-EGC §9; no other glossary
    row's denotation changed by the escalated items
  8 inline verification — kyverno phase placement has no runtime effect (no Application exists
    live); ArgoCD v3.5.5 controller binary contains "one or more synchronization tasks are not
    valid" and "is not permitted in project"; whole-sync abort semantics not read from source
blocked:
  a conftest run comparing main.tf (hcl2) with values.yaml from a scratchpad policy was refused
    by the protocol gate; not retried
escalated:
  none
```
