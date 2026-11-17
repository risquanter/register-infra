---
name: infra-requesting-review
description: Use when completing infra tasks, implementing Helm charts, NetworkPolicies, ArgoCD apps, or security manifests before committing. Says when a review is due, which review tiers run, and which static checks are green first.
user-invocable: true
---

# Requesting Review — Register Infra

A review is run by the three global review tiers. This skill says when one is
due and what has to be green before it starts.

**Core principle:** A broken NetworkPolicy or misconfigured SecurityPolicy is
silent in git. It only fails in the cluster. Review catches it in the diff.

---

## When a review is due

**Mandatory:**
- After completing a plan phase
- After adding or modifying: Helm chart templates, NetworkPolicies, Gateway API and Envoy Gateway manifests,
  ArgoCD Applications or AppProjects, OPA/Rego files, conftest policies, SOPS secrets
- Before committing anything that touches security resources (SecurityPolicy,
  ClientTrafficPolicy, EnvoyProxy, HTTPRoute matches, `failOpen`)
- Before merging any branch to `main`

**Optional but valuable:**
- When a `helm lint` or `conftest` error is unclear
- After a refactor that touches multiple files

---

## Step 1 — The static checks are green

```bash
helm lint infra/helm/<chart>
conftest test infra/k8s/ --policy tests/conftest/
conftest test --combine --namespace combined -p tests/conftest/policy/combined infra/k8s/gateway/
opa test infra/helm/opa/policies/ tests/opa/ -v
```

A red check is fixed before the review starts. A review of a red tree reports
the failure the check already reported.

## Step 2 — Run the tiers the entry triggers select

The entry triggers in `~/.claude/skills/review-protocol/SKILL.md` are computed
from the diff's paths before any review agent is spawned. They decide which
tiers run:

| Command | Runs | Reads as its criteria |
|---|---|---|
| `/code-review-routine` | always, and first | `infra-code-quality-review`, the approved plan and its inventory |
| `/code-review-complex` | when a complex trigger matches, or routine escalates; scoped to those areas | `infra-code-quality-review`, the decision records `infra-adr-constraints` routes to |
| `/security-review-deep` | when a security trigger matches, or a lower tier escalates | `infra-security-review`, ADR-INFRA-012 for supply chain |

Most diffs here match a security trigger, because the edge manifests,
NetworkPolicies, OPA policies, secrets and AppProjects are all on that list.

Each tier appends its coverage entry to `docs/reviews/REVIEW-<branch>.md`. The
next tier receives it in its spawn prompt.

## Step 3 — After the report

The report is a presentation, and the session halts after it. The disposition
of each finding is the user's. A tier writes only what the write boundary in
`review-protocol` permits, and a write in a gated path also needs an approved
plan's inventory to name the file.

---

## Quick pre-flight

```
[ ] helm lint passes with zero errors
[ ] conftest test passes with zero failures, per-file and combined
[ ] opa test passes (if OPA files changed)
[ ] No *.enc.yaml contains plaintext — sops --decrypt | grep "kind: Secret" to verify
[ ] No :latest or mutable image tag added
[ ] No new repoURL that isn't in ADR-INFRA-012 §7 approved list
[ ] ADR compliance checklist in infra-code-quality-review Pass 1 cleared
```

---

## Mandatory Pre-Commit Gate

Before any `git push` to `main`, all of the following must be green:

```bash
# Static checks (no cluster required)
helm lint infra/helm/*/
conftest test infra/k8s/ --policy tests/conftest/
conftest test --combine --namespace combined -p tests/conftest/policy/combined infra/k8s/gateway/
opa test infra/helm/opa/policies/ tests/opa/ -v

# Render check — catch template errors and whitelist gaps
for chart in infra/helm/*/; do
  helm template "$(basename $chart)" "$chart" --namespace infra \
    | grep "^kind:" | sort | uniq
done
```

The live tier, `bats tests/bats/`, needs a running cluster. Work whose BATS
suites have not run green is not done.

---

## Red Flags — Never Do These

- Skip review because "it's just a comment fix" — security comments are often load-bearing
- Commit with a failing conftest — the policy exists because something bad happened before
- Add a new container image without the supply chain check (infra-security-review Pass S5)
- Push while a decision from a review is unruled
