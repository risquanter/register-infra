---
name: infra-dev
description: "Dev workflow for the register-infra project. Use for: kubectl cluster inspection, helm lint/template/upgrade, ArgoCD sync and diff, SOPS encrypt/decrypt, bats/conftest test invocation, k3d cluster management, zed SpiceDB CLI, post-sleep recovery, image build/push to the k3d registry, and common operational one-liners."
user-invocable: false
---

# Register Infra Dev Workflow

## Cluster State

```bash
# All ArgoCD applications — sync + health status
kubectl get applications -n argocd

# Pods across all workload namespaces
kubectl get pods -n register && kubectl get pods -n infra && kubectl get pods -n argocd

# Recent events (last 20, sorted)
kubectl get events -n register --sort-by=.lastTimestamp | tail -20
kubectl get events -n infra    --sort-by=.lastTimestamp | tail -20

# Resource usage
kubectl top pods -n register
kubectl top pods -n infra
```

---

## Post-Sleep Recovery

Run this after laptop suspend if pods are in CrashLoopBackOff or the edge proxy is unhealthy:

```bash
./scripts/post-sleep-recover.sh
```

Check the edge proxy after recovery:

```bash
kubectl -n register get pods -l gateway.envoyproxy.io/owning-gateway-name=register-ingress
```

---

## k3d Cluster

```bash
# Disk space: a node tainted node.kubernetes.io/disk-pressure leaves pods Pending.
# Checks and the ways to free space, each with its consequences: docs/DISK-SPACE.md
df -h / && docker system df

# List clusters
k3d cluster list

# Start/stop
k3d cluster start register-dev
k3d cluster stop register-dev

# Push a locally-built image to the k3d registry the cluster pulls from.
# Full build → push → rollout loop: docs/IMAGE-DEPLOY.md. Use a fresh version tag.
REG=k3d-registry.localhost:5000
docker tag local/<image>:<tag> $REG/<image>:<tag> && docker push $REG/<image>:<tag>
# Examples:
docker tag local/register-server:$V $REG/register-server:$V && docker push $REG/register-server:$V
docker tag local/frontend:$V        $REG/frontend:$V        && docker push $REG/frontend:$V
docker tag local/irmin-prod:3.11    $REG/irmin-prod:3.11    && docker push $REG/irmin-prod:3.11
```

---

## Helm

```bash
# Lint a chart (catches YAML and template errors)
helm lint infra/helm/<chart>

# Render templates locally (no cluster connection)
helm template <release> infra/helm/<chart> --namespace <ns> | less

# Render with custom values
helm template opa infra/helm/opa --namespace register -f infra/helm/opa/values.yaml

# Diff against live cluster (requires helm-diff plugin)
helm diff upgrade <release> infra/helm/<chart> -n <ns>

# Upgrade (use ArgoCD in normal operation; this is for emergency manual apply)
helm upgrade --install <release> infra/helm/<chart> -n <ns> --atomic
```

---

## ArgoCD

```bash
# Login (default local port-forward)
kubectl port-forward svc/argocd-server -n argocd 8080:443 &
argocd login localhost:8080 --insecure --username admin \
  --password $(kubectl -n argocd get secret argocd-initial-admin-secret \
    -o jsonpath="{.data.password}" | base64 -d)

# Sync a single application
argocd app sync <app-name>

# Show diff (what ArgoCD would apply)
argocd app diff <app-name>

# Force refresh (re-read git)
argocd app get <app-name> --refresh

# List all apps with sync status
argocd app list
```

---

## SOPS

```bash
# Encrypt a new secret file. Recipients (primary YubiKey + offline backup) come
# from .sops.yaml creation_rules — no inline --age. Model: docs/SECRETS-BOOTSTRAP.md.
sops --encrypt <plaintext>.yaml > infra/secrets/<name>.enc.yaml
rm <plaintext>.yaml   # never commit plaintext

# Decrypt for inspection (pipe to stdout, never write to disk; YubiKey touch).
sops --decrypt infra/secrets/<name>.enc.yaml

# Edit in-place (decrypts, opens $EDITOR, re-encrypts on save; YubiKey touch).
sops infra/secrets/<name>.enc.yaml

# ArgoCD does NOT decrypt SOPS — the operator applies decrypted Secrets by hand:
#   sops --decrypt infra/secrets/<name>.enc.yaml | kubectl apply -f -
```

---

## OPA Unit Tests

```bash
# Run all OPA unit tests
opa test infra/helm/opa/policies/ tests/opa/ -v

# Run with coverage
opa test infra/helm/opa/policies/ tests/opa/ --coverage

# Evaluate a single rule against example input (debugging)
opa eval -d infra/helm/opa/policies/allow.rego \
  -i <input.json> "data.register.authz.allow"
```

---

## Conftest (Static Policy Checks)

```bash
# Run all conftest policies against all k8s manifests
conftest test infra/k8s/ --policy tests/conftest/

# Run against a specific directory
conftest test infra/k8s/gateway/ --policy tests/conftest/

# Checks that need every edge manifest at once (one SecurityPolicy per route)
conftest test --combine --namespace combined -p tests/conftest/policy/combined infra/k8s/gateway/

# Run against rendered Helm output
helm template opa infra/helm/opa | conftest test - --policy tests/conftest/

# Run static checks only (no cluster needed — use in CI or offline)
./tests/run-regression.sh --static-only
```

---

## Bats (Behavioural Tests — Requires Running Cluster)

```bash
# Run named suites against the local cluster: checks the API server and the
# disk-pressure taint first, then stops at the first failing suite
tests/bats/run-suites.sh encryption
tests/bats/run-suites.sh all

# Run all bats suites
bats tests/bats/

# Run a single suite
bats tests/bats/header-security.bats
bats tests/bats/opa-authz.bats
bats tests/bats/encryption.bats

# Run with TAP output
bats --tap tests/bats/

# Full regression (static + live)
./tests/run-regression.sh
```

Prerequisites: running cluster, Gateway `register-ingress` Programmed, Keycloak reachable.
Suites reach the edge at `INGRESS=https://localhost:8443` (the k3d mapping of port 443).
Set `KEYCLOAK_TOKEN` env var for JWT-dependent tests:

```bash
export KEYCLOAK_TOKEN=$(curl -s -X POST \
  http://keycloak.infra.svc.cluster.local/realms/register/protocol/openid-connect/token \
  -d "grant_type=password&client_id=register-api&username=<user>&password=<pass>" \
  | jq -r .access_token)
```

---

## Closing a plan

A plan is closed when every item in it has landed green and its status line
says so. Closing it has two mechanical parts, and the agent presents both as
one block after the landing commit block, with the plan's name filled in. The
user runs it; the agent never touches the token or moves a plan.

**The token line goes first.** The approval token holds one approved plan per
line, and the gate reads every line on every gated edit. A line naming a plan
whose file has moved makes the gate deny every gated edit, so the line is
deleted before the file is moved.

**The plan and its inventory move together.** Implemented plans live in
`docs/archive/plans/` under a `DONE-` prefix, and the inventory moves with the
same prefix so the two stay paired by name. `git mv` keeps the history and
stages the move. A superseded plan that was never implemented carries the
`ARCHIVE-` prefix instead.

```bash
P=PLAN-<NAME>; sed -i "\#^docs/plans/$P.md\$#d" .claude/protocol/approved && git mv docs/plans/$P.md docs/archive/plans/DONE-$P.md && git mv docs/plans/$P-INVENTORY.md docs/archive/plans/DONE-$P-INVENTORY.md && echo "--- token now approves ---" && cat .claude/protocol/approved && echo "--- files still naming the old path ---" && grep -rln "docs/plans/$P" docs README.md CLAUDE.md .claude/skills
```

The last command lists every document that still names the plan at its old
path. Those references are repointed at `docs/archive/plans/DONE-$P.md` in the
same pass, and the agent lists each file it changed. The move and the
repointed references land as their own commit, so the landing commit's diff
stays the change itself:

```bash
git add <each repointed file>
git commit -S -m "plan: PLAN-<NAME> implemented, archived as DONE-PLAN-<NAME>"
```

A plan with no inventory, which is one that never reached implementation,
drops the second `git mv`.

---

## SpiceDB (`zed` CLI)

All `zed` commands require port-forward to the SpiceDB Service (HTTP REST on :8080):

```bash
# Port-forward (keep running in a separate terminal)
kubectl -n infra port-forward svc/spicedb 8080:8080 &

# Apply schema from register repo (DO NOT copy schema.zed here — ADR-INFRA-011)
zed schema write \
  --endpoint localhost:8080 \
  --token "$(sops --decrypt infra/secrets/spicedb.enc.yaml | yq .stringData.preshared-key)" \
  < /path/to/register/infra/spicedb/schema.zed

# Read current schema
zed schema read \
  --endpoint localhost:8080 \
  --token "<preshared-key>"

# Write a test relationship
zed relationship create \
  --endpoint localhost:8080 --token "<preshared-key>" \
  "workspace:<workspaceId>#editor@user:<userId>"

# Check a permission
zed permission check \
  --endpoint localhost:8080 --token "<preshared-key>" \
  "workspace:<workspaceId>" design_write "user:<userId>"
```

---

## Common Debugging One-Liners

```bash
# Namespace labels (Pod Security levels)
kubectl get namespace register -o jsonpath='{.metadata.labels}' | jq

# Edge proxy access logs (one line per request, with the response code)
kubectl -n register logs -l gateway.envoyproxy.io/owning-gateway-name=register-ingress --tail=50 -f

# OPA decision logs (input.attributes.request.http.headers shows what the proxy forwarded)
kubectl -n opa-system logs -l app.kubernetes.io/name=opa --tail=50 -f

# Cilium drops (a rule that should admit a flow and does not)
kubectl -n kube-system exec ds/cilium -- cilium-dbg monitor --type drop

# ArgoCD sync full details
kubectl -n argocd describe application <app-name>

# Decode a SOPS secret value that ArgoCD has decrypted and applied
kubectl -n <ns> get secret <name> -o jsonpath='{.data.<key>}' | base64 -d

# Port-forward to any service for local testing
kubectl -n register port-forward svc/register  8090:8090 &
kubectl -n infra    port-forward svc/keycloak  8081:80   &
kubectl -n infra    port-forward svc/spicedb   8080:8080 &
kubectl -n argocd   port-forward svc/argocd-server 8443:443 &
```

---

## Envoy Gateway and Cilium Diagnostics

```bash
# Gateway and routes — Programmed / Accepted conditions
kubectl -n register get gateway,httproute

# SecurityPolicies — read .status.ancestors[].conditions: every one Accepted, none Conflicted
kubectl -n register get securitypolicy -o yaml

# ClientTrafficPolicy and EnvoyProxy
kubectl -n register get clienttrafficpolicy,envoyproxy

# The controller
kubectl -n envoy-gateway-system get pods,svc

# Cilium datapath and encryption
cilium status
kubectl -n kube-system exec ds/cilium -- cilium-dbg encrypt status

# Check NetworkPolicy
kubectl get networkpolicy -n register
kubectl get networkpolicy -n infra
```
