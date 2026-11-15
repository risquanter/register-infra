# PLAN-KATA — Kata Containers: pods that parse untrusted input run inside their own virtual machine

**Status:** Draft. It confers no implementation coverage. It waits on a prerequisite outside this repository: a node with KVM (§4). KATA-D-1 and KATA-D-2 are open.
**Written:** 2026-11-14
**Depends on:** `docs/plans/PLAN-EGC-ENVOY-GATEWAY-CLUSTER.md` and `docs/plans/PLAN-TLS-TRANSPORT-SECURITY.md` landed.
**Built from:** §5.0 and decision WSS-D-16 of `docs/archive/plans/ARCHIVE-PLAN-WSS-WORKSPACE-SEPARATION.md`. The user ruled there on 2026-11-13 that Kata Containers is the isolation measure. That plan applied it to one pod per workspace. Per-workspace pods were dropped, so this plan applies it to the pods that exist.
**Decision labels:** `KATA-D-<n>`, numbered from 1 in this document.

---

## 1. Goal

A pod that handles input from outside the cluster runs inside a small virtual machine with its own kernel. A process that breaks out of its container then reaches that guest kernel and not the node.

## 2. Terms

- **Container runtime.** The program that starts a pod's processes. The default one, `runc`, starts them as ordinary Linux processes on the node, confined by the node's kernel.
- **Kata Containers.** A container runtime that starts each pod inside a guest virtual machine. The pod's image, its environment and its Kubernetes objects are the same as under `runc`.
- **KVM** (Kernel-based Virtual Machine). The Linux kernel module that runs hardware-isolated guests. It needs the CPU's virtualization extensions, and Kata needs it.
- **RuntimeClass.** The Kubernetes object that names a runtime. A pod selects one with `runtimeClassName`.

## 3. Design

### 3.1 What changes

The cluster gains a `RuntimeClass`:

```yaml
# infra/k8s/runtime/runtimeclass-kata.yaml  (new)
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: kata
handler: kata        # the handler name the Kata installation registers with containerd; confirmed by K-1
```

Each chart whose pod is selected by KATA-D-1 gains one line in its pod template, `runtimeClassName: kata`, set through a chart value so that an environment without KVM can leave it out (ADR-INFRA-014).

Nothing else changes. The images, the `Service` objects, the routes and the NetworkPolicies stay as PLAN-EGC and PLAN-TLS leave them. The register server needs no change.

### 3.2 What it adds, and what it does not

Today a process that escapes its container is on the node, beside every other pod's processes and the kubelet's credentials. Under Kata it is inside a guest that holds one pod.

It does not change what a compromised process can reach over the network. That stays the job of Cilium's rules and of the TLS of PLAN-TLS. A compromised register server under Kata still holds its database login and its SpiceDB key.

### 3.3 Installing Kata

Kata is installed on the node and registered with containerd. That is a new external artifact with node-level privilege, so it is tier T1 under ADR-INFRA-012 and passes that review before adoption: the vendor's own release, an exact pin, 90 days since release, a security disclosure address. How it is installed on k3s is unverified and is check K-1.

## 4. Prerequisite: a node with KVM

Measured on the development machine on 2026-11-13: `/dev/kvm` does not exist and the CPU reports neither `vmx` nor `svm`. Kata cannot run there. The user stated on the same day that development moves to a different machine. KVM on that machine is the prerequisite to confirm:

```bash
ls -l /dev/kvm; grep -cE 'vmx|svm' /proc/cpuinfo
```

The device must exist and the count must be above zero.

On k3d the node is itself a Docker container, so `/dev/kvm` must also be passed into it. Whether Kata then runs inside that container is part of K-1.

Hetzner Cloud servers offer no nested virtualization, so Kata cannot run on one. That is KATA-D-2.

## 5. Decisions

**KATA-D-1 — open: which pods run under Kata.**
Five kinds of pod handle a request: the Envoy Gateway proxy, the frontend nginx, the register server, OPA and Irmin. The first three parse bytes a client sent. OPA receives headers and a body prefix from the proxy. Irmin is reached only by register.

- **A) The register server only.** It runs the largest amount of this project's own code on client input: the request decoders, the query-language parser, the simulation. Pros: one guest; the smallest added memory. Cons: the frontend and the proxy stay ordinary processes on the node. Example: an attacker who takes over the register process is inside a guest; one who takes over nginx is on the node.
- **B) The register server and the frontend.** Both of this project's images that face client bytes. Pros: every image built here is in a guest. Cons: two guests. Example: taking over either lands in a guest.
- **C) Every pod in the `register` namespace**, the proxy, OPA and Irmin included. Pros: one rule, checkable by a policy on the namespace. Cons: Irmin's volume must mount into a guest, which is unverified (K-4); the proxy is managed by Envoy Gateway's controller, and whether its pod template accepts a runtime class is unverified (K-5); the most memory. Example: `kubectl -n register get pods -o custom-columns=NAME:.metadata.name,RT:.spec.runtimeClassName` shows `kata` on every row.

Recommendation: none until K-3, K-4 and K-5 have run. They decide whether C is possible and what each guest costs.

**KATA-D-2 — open: what the hosted environment is, given that Hetzner Cloud has no KVM.**
`infra/terraform/envs/hetzner/` targets Hetzner Cloud servers and is not yet provisioned.

- **A) A dedicated server in place of a cloud server.** Dedicated machines expose the CPU's virtualization extensions. Pros: Kata runs in the hosted environment as it does locally. Cons: the Terraform environment is rewritten for a different product; a dedicated server is provisioned in hours, not seconds, and is billed by the month. Example: the hosted cluster's pods run in guests.
- **B) Kata locally only, the hosted environment on `runc`.** Pros: the Hetzner environment stays as written. Cons: the hosted environment, the one exposed to the internet, lacks the measure. The chart value of §3.1 is then what differs between the two. Example: the isolation exists on the development machine and not in production.

Recommendation: none. The premise that Hetzner dedicated servers pass the check of §4 is unverified, and the cost of each is a fact only the user holds.

## 6. Verification

Checks K-1 to K-5 are premises. They run first, on the node of §4.

| Check | Command | Settles |
|---|---|---|
| K-1 Kata runs on the cluster | one pod with `runtimeClassName: kata` in a scratch namespace; `kubectl exec <pod> -- uname -r` against `uname -r` on the node | the pod is Ready and the two kernel versions differ |
| K-2 admission | the same pod created in the `register` namespace | the `restricted` Pod Security level and Kyverno's `inject-seccomp-profile.yaml` admit it unchanged |
| K-3 cost | node memory before and after ten idle Kata pods | the memory each guest adds |
| K-4 volume in a guest | an Irmin pod under Kata writes, restarts and re-reads its data directory on a `local-path` volume | whether KATA-D-1 option C is possible for the store |
| K-5 the proxy's runtime class | set the runtime class on the proxy's pod template through the `EnvoyProxy` resource at the pinned version | whether KATA-D-1 option C is possible for the proxy |

| Check | Command | Expected |
|---|---|---|
| K-6 policies still apply | `tests/bats/network-isolation.bats` and `tests/bats/encryption.bats` against the Kata pods | pass unchanged |
| K-7 selected pods are in guests | `kubectl -n register get pods -o custom-columns=NAME:.metadata.name,RT:.spec.runtimeClassName` | `kata` on every pod KATA-D-1 selects (`tests/bats/pod-security.bats`) |
| Suite | `mise run test` | exit code 0, strict mode |

## 7. Phases

| Phase | Work | Done when |
|---|---|---|
| 0 | Confirm §4. Run K-1 to K-5. Rule KATA-D-1 and KATA-D-2. Run the ADR-INFRA-012 review of the Kata release. Write ADR-INFRA-020. Update `.claude/skills/infra-adr-constraints/SKILL.md`. | the open-decisions list is empty; the plan is completed with the install method K-1 found and presented for approval |
| 1 | The Kata installation and the `RuntimeClass`. | K-1 passes from a clean bring-up |
| 2 | `runtimeClassName` in the selected charts, by chart value. A conftest policy that the selected workloads carry it. | K-2, K-6 and K-7 pass |
| 3 | `docs/SECURITY-FLOW.md`, `docs/THREAT-CATALOG.md` and the tutorial set. | a reader finds which pods run in guests and why |

## 8. Decision-record alignment

| Record | Effect |
|---|---|
| ADR-INFRA-020 (new, this plan) | Which pods run under Kata, what that isolates, and the KVM requirement on a node. |
| ADR-INFRA-012 | The Kata release is T1. Its approval record is written at the pin. |
| ADR-INFRA-014 | The runtime class is an environment-coupled value where KATA-D-2 rules option B. |
| ADR-INFRA-003 | `RuntimeClass` is cluster-scoped. It is added to the `platform` AppProject's cluster whitelist, which is decision trigger 1 of the working protocol. Phase 0 presents the exact change. |
| ADR-INFRA-008 | Compliant if K-2 passes. If Kyverno's mutation does not fit a Kata pod, that is a deviation to present. |

## 9. File scope

This is not the final inventory. It is written when phase 0 has ruled the decisions.

Created: `infra/k8s/runtime/runtimeclass-kata.yaml`; `tests/conftest/policy/runtimeclass.rego`; `docs/adr/ADR-INFRA-020.md`.

Modified: the charts KATA-D-1 selects under `infra/helm/`; `infra/terraform/modules/platform/` or the node image, per K-1; `infra/argocd/projects/platform.yaml`; `tests/bats/pod-security.bats`; `docs/SECURITY-FLOW.md`, `docs/THREAT-CATALOG.md`, `docs/GITOPS-OPERATIONS.md`, `docs/TODO.md`; `.claude/skills/infra-adr-constraints/SKILL.md`.

Sibling repository `register`: none. The images are unchanged under Kata.

## 10. Terminology impact

`docs/GITOPS-OPERATIONS.md` gains glossary rows for "Kata Containers" and "RuntimeClass". Register's `docs/user/TERMINOLOGY.md` is unaffected.
