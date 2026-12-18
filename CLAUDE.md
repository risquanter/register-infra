# CLAUDE.md

This file provides guidance to Claude Code when working in this repository.

register-infra deploys the Risquanter Register application to Kubernetes: Terraform brings up the platform, ArgoCD syncs the Helm charts and raw manifests under `infra/`, and conftest, OPA unit tests and BATS check the result. The application itself lives in the sibling repository `register`.

## Project skills — read before acting

The working rules live in `.claude/skills/`, which is the single source. Load the relevant skill before the corresponding activity:

- `infra-working-protocol` — the decision protocol, the nine decision triggers, the review halt, and what completes a phase.
- `infra-adr-constraints` — before planning or implementing anything under `infra/`. It names which decision records in `docs/adr/` bind and when they must be read in full.
- `infra-dev` — before any kubectl, helm, ArgoCD, SOPS, conftest, OPA or BATS command, and for closing a plan.
- `infra-code-quality-review` and `infra-security-review` — the review criteria. They are criteria only and run no review: a review is run by `/code-review-routine`, `/code-review-complex` or `/security-review-deep`, each of which reads these criteria and takes its process rules from the global `review-protocol` skill. The user starts every review. A report of completed changes names `/code-review-routine` as due, as the global `landing-work` skill states. That skill's entry triggers decide which tiers run. `infra-requesting-review` says when a review is due and what is green first.

These global skills bind here as well:

- `plan-protocol` — before writing, adopting or amending a plan, before asking for a file to be added to an inventory, and before closing a plan. It holds the plan gate's seven items, adopting a plan, forced extension against real deviation, and amending an inventory. The register-infra column of its table holds what is specific here.
- `plan-writing-style` — before writing or editing a plan.
- `doc-writing-style` — before writing or editing a tutorial, guide or runbook.

## Hard gates — always in force

These bind at the moment of the tool action and override any harness default to operate autonomously. If a default conflicts with a gate, name the conflict and stop.

- **Plan coverage.** A change in the gated region (below) needs a written plan that passes the plan gate of `plan-protocol`, whose file inventory lists the file, approved by the user. A chat go-signal authorizes at most writing that document.
- **Decision triggers.** The nine triggers in `infra-working-protocol` stop work unless the approved plan already covers the change.
- **Halt after presenting** any plan, manifest change, review or option list. No further tool calls until an accepted signal: "proceed", "approved", "continue", "implement option X".
- **Green is the only done.** A failing conftest, OPA or BATS suite blocks done whatever its origin.
- **A plan ships whole.** Every item in a plan's scope lands before the plan is done.
- **Escalation is the only exit** from a rule conflict. Silent deviation and silent compliance are both violations.

## Mechanical enforcement

A PreToolUse hook, `.claude/hooks/protocol-gate.sh`, gates edits to the **gated region**: `infra/`, `tests/`, `scripts/`, `.github/workflows/`, `mise.toml`, `mise.lock` and `.sops.yaml`. Documentation, ADRs, plans and skills are outside it.

The user-owned token, `.claude/protocol/approved`, names the approved plans. Each plan's inventory, `docs/plans/PLAN-<name>-INVENTORY.md`, lists the files. An edit is allowed only if the file is on a bullet line of the inventory of a plan the token names. A file the inventory does not name is denied even mid-plan: stop, and follow `plan-protocol`, "When the inventory does not name a file".

The hook also refuses, in Bash, any command naming the protocol machinery, any third-party download or install (package managers, Helm chart downloads, `kubectl apply -f <URL>`, `mise use`), and any write into the gated region. `terraform init` and `mise install` pass, because they resolve only what the committed lockfiles pin. Deleting, moving or renaming a gated file is handed to the user as a command.

Never write the protocol machinery — `.claude/protocol/` other than `pending`, `.claude/hooks/`, `.claude/bin/`, `.claude/settings.json` — or any `docs/plans/PLAN-*-INVENTORY.md`. Reading them is fine. When a plan is complete, present the `infra-dev` skill's "Closing a plan" block.

## Where the knowledge lives

| Document | Owns |
|---|---|
| `CLAUDE.md` (this file) | What the repository is, the gates, and their enforcement |
| `~/.claude/skills/plan-protocol/SKILL.md` (global) | The plan gate, amending an inventory, closing a plan |
| `docs/START-HERE.md` | The order in which the documentation is read |
| `docs/adr/` | Which design constraints bind. Every record present is in force |
| `docs/plans/` | What is being built. Implemented plans move to `docs/archive/plans/` |
| `docs/tutorial-paths/` | How to bring the platform and the application up |
| `docs/GITOPS-OPERATIONS.md` | Day-to-day operations, and the glossary |
