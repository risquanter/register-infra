---
name: infra-code-quality-review
description: "register-infra's functional-correctness and maintainability review criteria — criteria only, carrying no process rules and performing no review. Read by code-review-routine and code-review-complex; the process rules are in review-protocol. Covers Helm charts, ArgoCD apps, Gateway API and Envoy Gateway manifests, NetworkPolicies, OPA Rego, conftest policies, Terraform. Trust-boundary checks are in infra-security-review."
user-invocable: true
argument-hint: "files or diff to review (attach changed files, or describe the scope)"
---

# Infrastructure Quality Review — Register Infra

These are register-infra's functional-correctness criteria. This document
performs no review and writes nothing. The process rules are in
`~/.claude/skills/review-protocol/SKILL.md`: the file scope, the write boundary,
the halt after presenting, the decision-guide vehicle and the output contract.
A review is run by `/code-review-routine` and, where the entry triggers select
it, `/code-review-complex`. Each reads these criteria and applies them.

For each criterion a review reports one of:

- **PASS** — no issues found
- **FINDING (severity)** — issue, location, concrete fix

Severities: **MUST-FIX** (blocks commit) · **SHOULD-FIX** (quality debt) · **NOTE**

Severity is the reviewer's to assess. The disposition of every finding is the
user's.

The criteria below are not exhaustive. Use general principles and industry best
practices to catch issues the checklist has not anticipated.

## Ownership Boundary with infra-security-review

This skill checks **functional correctness**: does the configuration do what it is
supposed to do (traffic that should flow, flows; charts render; references resolve).
`infra-security-review` owns **trust-boundary integrity**: what should not be
possible, isn't. Each rule lives in exactly one skill — do not re-check the other
skill's rules here.

Whether `/security-review-deep` runs on a diff is decided by the security entry
triggers in `review-protocol`, computed from the diff's paths. Each area those
triggers name has its checks in one pass of `infra-security-review`:

- New or changed external artifacts (images, charts, Actions, providers) → Pass S5
- Secrets, credentials, or `infra/secrets/` → Pass S4
- SecurityPolicy, ClientTrafficPolicy, EnvoyProxy, HTTPRoute, Gateway, ReferenceGrant → Passes S1–S3
- Default-deny policies, cross-namespace access rules → Pass S3
- OPA allow/deny logic, role names, header parsing → Pass S2
- AppProject whitelists/destinations, `Replace=true`, fail-closed settings → Passes S7–S8
- Pod security context, Pod Security labels → Pass S6
- Security-relevant values duplicated across files, inline policy embedding → Pass S10

---

## Pass 1 — ADR Compliance

Check all ADRs in `docs/adr/` that are relevant to the diff. All are in force.

**Quality-owned checklist (MUST-FIX if violated):**

- [ ] OPA's Application is in `platform` and deploys into `opa-system`, with the `ReferenceGrant` there and `opa-system` in Envoy Gateway's watch list (ADR-INFRA-002 §4)
- [ ] Every ArgoCD Application references a project that exists (ADR-INFRA-003; referential checks in Pass 5)
- [ ] Every flow a new workload needs has a rule on the destination's container port, in both directions where both are default-deny (ADR-INFRA-018 §4; see Pass 3)
- [ ] Every HTTPRoute is named by exactly one SecurityPolicy (ADR-INFRA-018 §1; `conftest test --combine` with `tests/conftest/policy/combined/`)

Security-critical ADR items (fail-closed HA, default-deny presence, wildcard
whitelists, SOPS-only secrets, `x-user-roles` vs `parsed_jwt`, `not denied`
integration, inline policy embedding, issuer-sync annotations) are checked by
`infra-security-review`. They are not duplicated here. A diff that touches any of
them matches a security entry trigger, so `/security-review-deep` runs on it.

---

## Pass 2 — Helm Chart Correctness

For every new or changed Helm chart template:

- Does `helm lint infra/helm/<chart>` pass with zero errors? → **MUST-FIX** if not.
- Does `helm template <release> infra/helm/<chart> --namespace <ns>` render without
  errors? → **MUST-FIX** if not.
- Do the rendered resource `kind`s match exactly what is in the AppProject
  `namespaceResourceWhitelist`? (`helm template | grep "^kind:" | sort | uniq`)
  → **MUST-FIX** if a kind is rendered but not whitelisted — the sync will fail.
  (The reverse — whitelisted but never rendered — is least-privilege attack surface,
  owned by security review Pass S7.)
- Are all helper functions in `_helpers.tpl` named with the chart prefix
  (`spicedb.name`, not `name`)? Naming collisions between charts cause subtle bugs. → **MUST-FIX** if unprefixed.
- Are values used in templates present in `values.yaml` with sane defaults? A missing
  value key causes silent empty-string substitution or template errors. → **MUST-FIX.**
- Are resource limits AND requests set on every container? Limits without requests
  is valid but unusual; neither is a resource governance gap. → **SHOULD-FIX.**

Pod security context hardening (`automountServiceAccountToken`, `seccompProfile`)
is owned by security review Pass S6.

---

## Pass 3 — NetworkPolicy Functional Correctness

For every new or changed NetworkPolicy or CiliumNetworkPolicy, check that traffic
that MUST flow, can flow:

- Does a new service have a matching ingress AND egress policy? A one-sided policy
  (ingress only, no egress) silently breaks DNS and upstream connections. → **MUST-FIX.**
- Does every default-deny namespace have a DNS egress rule (UDP+TCP port 53)?
  Without it, pods start successfully, then fail at the first service call with a
  connection timeout — not a "DNS denied" message. → **MUST-FIX** if missing.
- Is the port in each rule the destination pod's **container** port, not the
  Service port? Cilium matches after the Service is translated, so a rule on a
  Service port that differs from the container port (Keycloak: Service 80, pod
  8080) matches nothing. → **MUST-FIX** if wrong.
- Does the `world` rule name the proxy's container port 10443, not the listener
  port 443? Envoy Gateway serves listener 443 from 10443. A rule on 443 drops every
  external request. → **MUST-FIX** if wrong.
- Do the edge proxy pods (`gateway.envoyproxy.io/owning-gateway-name: register-ingress`)
  have egress to every destination they call — frontend 8080, register 8090, OPA 9191, Keycloak
  8080 in `infra`, the controller's configuration port in `envoy-gateway-system`?
  A missing one shows as 503s, 401s on every token, or a Gateway that never becomes
  `Programmed`. → **MUST-FIX** if missing.

Whether the policy is TIGHT enough (default-deny presence, namespace-only selectors,
management-port reachability) is owned by security review Pass S3.

---

## Pass 4 — OPA / Rego Mechanics

For new or changed `.rego` files:

- Does `opa test infra/helm/opa/policies/ tests/opa/ -v` pass? → **MUST-FIX** if not.
- Does `conftest test infra/k8s/ --policy tests/conftest/` pass? → **MUST-FIX** if not.
- Does `conftest test --combine --namespace combined -p tests/conftest/policy/combined infra/k8s/gateway/` pass? The per-file run does not load these checks. → **MUST-FIX** if not.
- New allow rule: is it covered by at least one OPA unit test in `tests/opa/`? → **MUST-FIX** if missing.

Semantic authorization correctness — standalone `deny` rules, `json.unmarshal` vs
string split, role-name consistency across the identity chain — is owned by
security review Pass S2.

---

## Pass 5 — ArgoCD Application Integrity

For new or changed ArgoCD Application or AppProject manifests:

- Does every Application reference a `project` that exists in `infra/argocd/projects/`? → **MUST-FIX** if referencing a non-existent project.
- Does the project's `destinations` include the Application's target namespace? → **MUST-FIX** if not.
- Does the project's `namespaceResourceWhitelist` cover every kind the chart creates? Render and diff with `helm template | grep "^kind:"`. → **MUST-FIX** if gap.
- For upstream charts: is `syncOptions: [ServerSideApply=true]` present when the chart creates CRDs larger than 256 KB? Client-side apply stores the whole object in an annotation, which Kubernetes caps at 256 KB, so the sync fails. → **MUST-FIX** if the limit will be exceeded.
- Does `CreateNamespace=false` appear for namespaces managed by the `namespaces` Helm chart? Allowing ArgoCD to create a namespace bypasses PSS labels and LimitRange. → **SHOULD-FIX.**

Whitelist minimization, default-project usage, destination blast radius, and
`Replace=true` are owned by security review Pass S7.

---

## Pass 6 — Secret Wiring

- Are secret key names consistent with what the consuming chart references via
  `secretKeyRef`? A name mismatch causes `CreateContainerConfigError` on pod start. → **MUST-FIX.**
- Are bootstrap instructions for manually applying the secret before ArgoCD sync
  documented (in TODO.md or the chart README)? → **SHOULD-FIX** if missing.

Plaintext detection, SOPS encryption, per-namespace credential scoping, and
rotation procedures are owned by security review Pass S4.

---

## Pass 7 — Test Coverage

- New NetworkPolicy rule: does at least one bats test in `tests/bats/` exercise the
  allow/deny boundary it creates? → **SHOULD-FIX** if not.
- New conftest policy rule: does it have a corresponding input fixture or test case? → **SHOULD-FIX** if not.
- New OPA policy branch: is it covered by `tests/opa/allow_test.rego`? → **MUST-FIX** if not.
- Modified conftest policy: does `conftest test infra/k8s/ --policy tests/conftest/`
  still pass with no regressions? → **MUST-FIX** if new violations appear.

Whether tests probe the DENY side of security boundaries (not just the allow path)
is owned by security review Pass S11.

---

## Pass 8 — Comments and Documentation

- Are stale comments updated? (e.g., port numbers in comments that no longer match
  the rule, namespace references that changed, TODO items that were completed) → **SHOULD-FIX** if stale.
- Are TODO.md step items marked complete (`- [x]`) for work actually completed? → **SHOULD-FIX** if stale.

Security-load-bearing comments (fail-closed consequence comments, supply chain
approval records, the `world` front-door justification) are owned by
security review Passes S3, S5, and S8.

---

## Pass 9 — Plan Fidelity

This is a **MUST-FIX** criterion by default.

- Was the approved plan followed faithfully? Check file paths, port numbers, secret key names and resource names against the content the plan writes out, and every changed file against its inventory document.
- Were all Decision Triggers in `infra-working-protocol` honoured? No silent deviations.
- Were all Mandatory Review Halts observed?
- For every new external artifact: was the supply chain check (security review Pass S5) run before adoption?

---

## Pass 10 — Holistic Consistency

A systemic issue is one defect with several occurrences: a naming convention
violated in multiple files, a port number inconsistency between a NetworkPolicy
and a Service, a label mismatch between Deployment and Service selectors. It is
reported as one finding that names every occurrence by file and line, and its
fix covers all of them.

A partial fix of a systemic issue is a **SHOULD-FIX** finding in itself. It
leaves a state with both forms present, which is harder to complete later than
the original.
