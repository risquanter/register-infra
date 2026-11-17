# CLAUDE.md

This file provides guidance to Claude Code when working in this repository.

register-infra deploys the Risquanter Register application to Kubernetes: Terraform brings up the platform, ArgoCD syncs the Helm charts and raw manifests under `infra/`, and conftest, OPA unit tests and BATS check the result. The application itself lives in the sibling repository `register`.

## Project skills — read before acting

The working rules live in `.claude/skills/`, which is the single source. Load the relevant skill before the corresponding activity:

- `infra-working-protocol` — the decision protocol, the nine decision triggers, the review halt, and what completes a phase.
- `infra-adr-constraints` — before planning or implementing anything under `infra/`. It names which decision records in `docs/adr/` bind and when they must be read in full.
- `infra-dev` — before any kubectl, helm, ArgoCD, SOPS, conftest, OPA or BATS command, and for closing a plan.
- `infra-code-quality-review` and `infra-security-review` — the review criteria. They are criteria only and run no review: a review is run by `/code-review-routine`, `/code-review-complex` or `/security-review-deep`, each of which reads these criteria and takes its process rules from the global `review-protocol` skill. That skill's entry triggers decide which tiers run. `infra-requesting-review` says when a review is due and what is green first.

The global skills `plan-writing-style` and `doc-writing-style` bind here as well: the first before writing or editing a plan, the second before writing or editing a tutorial, guide or runbook.

## Hard gates — always in force

These bind at the moment of the tool action and override any harness default to operate autonomously. If a default conflicts with a gate, name the conflict and stop.

- **Plan coverage.** A change in the gated region (below) needs a written, quality-gated plan whose file inventory lists the file, approved by the user. A chat go-signal authorizes at most writing that document.
- **Decision triggers.** The nine triggers in `infra-working-protocol` stop work unless the approved plan already covers the change.
- **Halt after presenting** any plan, manifest change, review or option list. No further tool calls until an accepted signal: "proceed", "approved", "continue", "implement option X".
- **Green is the only done.** A failing conftest, OPA or BATS suite blocks done whatever its origin.
- **A plan ships whole.** Every item in a plan's scope lands before the plan is done.
- **Escalation is the only exit** from a rule conflict. Silent deviation and silent compliance are both violations.

## Mechanical enforcement

A PreToolUse hook, `.claude/hooks/protocol-gate.sh`, gates edits to the **gated region**: `infra/`, `tests/`, `scripts/`, `.github/workflows/`, `mise.toml`, `mise.lock` and `.sops.yaml`. Documentation, ADRs, plans and skills are outside it.

Two separate things authorize a gated edit. The user-owned token, `.claude/protocol/approved`, names the approved plan documents, one per line. The plan's inventory document beside it, `docs/plans/PLAN-<name>-INVENTORY.md`, lists the files. An edit is allowed only if the edited file appears as a full repo-relative path on a **bullet line** of the inventory of a plan the token names. A table row or a prose mention grants nothing, and an approved plan with no inventory document authorizes nothing.

A file the inventory does not name is denied even mid-plan, and the denial is presented in one of two ways:

- **A forced extension** — the approved work turns out to need a file the plan did not name. It has one defensible answer, so it is not a decision: state what the work set out to do, what it requires, and the path to add, then ask to extend.
- **A real deviation** — the plan's approach is wrong, or a choice with consequences on both sides has appeared. That is a Decision Required.

To have an inventory amended, write the block — the plan path on the first line, then one repo-relative path per line — with the Write tool to `.claude/protocol/pending`, show the same block in the chat, and stop. The user runs `.claude/bin/approve-inventory`, which prints what it read and applies it only when the user answers `y`. The pending file is a proposal and authorizes nothing by itself. A path must already exist; a file the plan will create is written `new: <path>`, which states that it does not exist yet so the user can check the claim. The protocol machinery under `.claude/` is never listed, and the skills need no listing because they are outside the gated region.

The hook also refuses, in Bash, any command naming the protocol machinery, any third-party download or install (package managers, Helm chart downloads, `kubectl apply -f <URL>`, `mise use`), and any write into the gated region. `terraform init` and `mise install` pass, because they resolve only what the committed lockfiles pin. A refused command goes back to the user verbatim, with what it does and why it is needed.

Never write the protocol machinery — `.claude/protocol/` other than `pending`, `.claude/hooks/`, `.claude/bin/`, `.claude/settings.json` — or any `docs/plans/PLAN-*-INVENTORY.md`; reading them is fine. These controls are deliberately not absolute. They catch careless mistakes and make a deliberate override unmistakable. Never attempt to get around one by any route. A weakness found in a control is a finding to report, never a licence to use it. When a plan is complete, present the `infra-dev` skill's "Closing a plan" block.

**Tool routing under the gate.** Read files with `Read`. Search with Bash `grep` and `find`, which are never gated. Edit the gated region with `Edit` or `Write` only. Deleting, moving or renaming a gated file is handed to the user as a command.

## The Plan Quality Gate

A plan document confers coverage only if it satisfies all seven items. A document failing one is a draft and confers nothing, however it was approved in chat.

1. **Exact content** — every manifest, Helm value, Rego rule, Terraform block and test the plan introduces or changes, written out in the plan, not described in prose.
2. **File inventory** — every file to create, modify or delete, by full repo-relative path, as bullet lines in the plan's inventory document. The plan carries a pointer to it, not the list. Only the user writes that document.
3. **ADR alignment** — which records in `docs/adr/` bear on the change and, for each, compliant or a flagged deviation awaiting a decision. A plan that adds, amends or retires a record updates the `infra-adr-constraints` distillation in the same plan.
4. **Open decisions** — every unresolved choice with its options, or an explicit statement that there are none.
5. **Verification** — the checks to add and the exact commands that must pass.
6. **Plan-writing conformance** — the document follows the global `plan-writing-style` skill: decisions labelled `<PLAN-CODE>-D-<n>`, references that resolve, acronyms expanded, constants with their origin.
7. **Terminology impact** — the glossary rows in `docs/GITOPS-OPERATIONS.md` the plan makes stale, or a statement that none are.

## Where the knowledge lives

| Document | Owns |
|---|---|
| `CLAUDE.md` (this file) | What the repository is, the gates, and their enforcement |
| `docs/START-HERE.md` | The order in which the documentation is read |
| `docs/adr/` | Which design constraints bind. Every record present is in force |
| `docs/plans/` | What is being built. Implemented plans move to `docs/archive/plans/` |
| `docs/tutorial-paths/` | How to bring the platform and the application up |
| `docs/GITOPS-OPERATIONS.md` | Day-to-day operations, and the glossary |
