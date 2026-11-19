# ──────────────────────────────────────────────────────────────────────────────
# Shared register-app probe-pod helper for bats suites
# (load "helpers/register-probe").
#
# Runs one HTTP request from a pod in the register namespace that is labelled
# like the register application, so Cilium applies the register pod's own rules
# to it. A suite uses it to show which connections those rules permit: a call
# the rules admit gets an HTTP status, a call they drop times out.
#
#  - The target is a path on the register Service, or a full URL when it begins
#    with http.
#  - With `token` the pod fetches its own Keycloak token in-cluster, so a
#    refusal cannot be explained by a missing credential. The token is created
#    and used inside the pod and never reaches the test runner or the pod spec.
#
# Pod identity matches the real application's: label
# app.kubernetes.io/name=register (the NetworkPolicies select by it, and an
# unlabelled pod falls into namespace default-deny) and a restricted-PSS
# security context (a bare pod is rejected by the namespace's PSS labels
# otherwise).
#
# Log contract: the first line is the HTTP status code, the second line is
# exit=<curl exit code>, and the remaining lines are the response body. Exit 28
# is a timeout, which is a connection Cilium dropped; exit 7 is a refusal, which
# means the packet reached the pod. The single line TOKEN_FAILED replaces all
# three when `token` was requested and the Keycloak exchange did not return one;
# callers skip on it rather than reading an unauthenticated result as an
# authenticated one.
#
# API:
#   register_probe <pod> <method> <path-or-url> <out> [token]
#       Synchronous: create the pod, wait for it, write the log to <out>,
#       delete the pod. Returns 0 iff the pod reached Succeeded.
#   register_probe_status <out>     the HTTP status line of a collected log
#   register_probe_exit   <out>     curl's exit code
#   register_probe_body   <out>     everything after the second line
#   register_probe_delete <pod>...  best-effort cleanup
#   policy_accepted <kind> <name>   an edge policy reports Accepted on every ancestor
#   security_policy <name>          a SecurityPolicy in register as JSON
#   opa_headers_for <marker>        the headers OPA received for a marked request
#   probe_marker                    a query string unique to one request
# ──────────────────────────────────────────────────────────────────────────────

REGISTER_URL="${REGISTER_URL:-http://register.register.svc.cluster.local:8090}"
KEYCLOAK_TOKEN_URL="${KEYCLOAK_TOKEN_URL:-http://keycloak.infra.svc.cluster.local/realms/register/protocol/openid-connect/token}"
KEYCLOAK_CLIENT_ID="${KEYCLOAK_CLIENT_ID:-register-web}"
# Demo realm fixtures, already carried by the other suites in this repo — not
# a credential with any standing outside a test realm.
KEYCLOAK_TEST_USER="${KEYCLOAK_TEST_USER:-demo-editor}"
KEYCLOAK_TEST_PASSWORD="${KEYCLOAK_TEST_PASSWORD:-editor-demo-2026}"

register_probe_apply() {
    local pod="$1" method="$2" path="$3" want_token="${4:-}"

    local token_step="TOKEN=''"
    local auth_arg=""
    if [ "$want_token" = "token" ]; then
        # The response is read with sed because the curl image carries no jq.
        token_step='TOKEN=$(curl -sS --max-time 15 \
            -d "grant_type=password" \
            -d "client_id=${KC_CLIENT}" \
            -d "username=${KC_USER}" \
            -d "password=${KC_PASSWORD}" \
            "${KC_URL}" \
          | sed -n "s/.*\"access_token\":\"\([^\"]*\)\".*/\1/p")
          if [ -z "${TOKEN}" ]; then echo TOKEN_FAILED; exit 0; fi'
        auth_arg='-H "Authorization: Bearer ${TOKEN}"'
    fi

    kubectl -n register delete pod "$pod" \
        --ignore-not-found --wait=true >/dev/null 2>&1 || true

    cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: register
  labels:
    app.kubernetes.io/name: register
spec:
  restartPolicy: Never
  # The probe never calls the Kubernetes API — no token in the container.
  automountServiceAccountToken: false
  containers:
    - name: curl
      # Vendor: curl project (official image org) — https://hub.docker.com/r/curlimages/curl
      # Security disclosure: https://curl.se/docs/security.html
      # Pinned: curl 8.21.0 (digest below) — the same digest the SpiceDB probe
      # helper already runs, so this adds no new external artifact.
      # Cooldown elapsed: released 2026-06-24 → pinned 2026-07-15 (21 days, T2 minor)
      # Approved: ADR-INFRA-012. Reviewed: 2026-07-15
      image: curlimages/curl@sha256:7c12af72ceb38b7432ab85e1a265cff6ae58e06f95539d539b654f2cfa64bb13
      env:
        - name: KC_URL
          value: "${KEYCLOAK_TOKEN_URL}"
        - name: KC_CLIENT
          value: "${KEYCLOAK_CLIENT_ID}"
        - name: KC_USER
          value: "${KEYCLOAK_TEST_USER}"
        - name: KC_PASSWORD
          value: "${KEYCLOAK_TEST_PASSWORD}"
      command: ["/bin/sh", "-c"]
      args:
        - |
          ${token_step}
          case "${path}" in http*) URL="${path}" ;; *) URL="${REGISTER_URL}${path}" ;; esac
          curl -sS -o /tmp/body -w '%{http_code}\n' --max-time 15 \\
            -X ${method} ${auth_arg} "\${URL}"
          echo "exit=\$?"
          cat /tmp/body 2>/dev/null || true
      securityContext:
        runAsNonRoot: true
        runAsUser: 100
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
        seccompProfile:
          type: RuntimeDefault
EOF
}

register_probe_collect() {
    local pod="$1" out="$2" phase="" i
    for i in $(seq 1 30); do
        phase=$(kubectl -n register get pod "$pod" \
            -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        case "$phase" in Succeeded|Failed) break ;; esac
        sleep 2
    done
    kubectl -n register logs "$pod" > "$out" 2>/dev/null || true
    echo "$phase" > "${out}.phase"
    [ "$phase" = "Succeeded" ]
}

register_probe_delete() {
    kubectl -n register delete pod "$@" \
        --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

register_probe() {
    local pod="$1" method="$2" path="$3" out="$4" want_token="${5:-}" rc=0
    register_probe_apply "$pod" "$method" "$path" "$want_token" || true
    register_probe_collect "$pod" "$out" || rc=1
    register_probe_delete "$pod"
    [ "$rc" -eq 0 ]
}

register_probe_status() { head -n1 "$1"; }
register_probe_exit()   { sed -n '2s/^exit=//p' "$1"; }
register_probe_body()   { tail -n +3 "$1"; }

# ── Edge policy state ─────────────────────────────────────────────────────────

# policy_accepted <kind> <name>
# True when every ancestor of the policy reports Accepted=True. Envoy Gateway
# reports a second policy on the same route as Accepted=False, reason
# Conflicted.
policy_accepted() {
    kubectl -n register get "$1" "$2" -o json 2>/dev/null | jq -e '
        [.status.ancestors[]?.conditions[]? | select(.type == "Accepted")]
        | length > 0 and all(.status == "True")' >/dev/null
}

# security_policy <name>
# The SecurityPolicy as JSON, or nothing when it is absent.
security_policy() {
    kubectl -n register get securitypolicy "$1" -o json 2>/dev/null || true
}

# opa_headers_for <marker>
# The request headers OPA received for the last request whose path carries the
# marker, read from OPA's console decision log (decisionLogsConsole: true in
# infra/helm/opa/values.yaml). OPA runs after the token filter, so these are
# the headers the proxy forwards upstream. --tail=-1 because a selector limits
# kubectl logs to ten lines per pod otherwise.
opa_headers_for() {
    kubectl -n opa-system logs -l app.kubernetes.io/name=opa --since=2m --tail=-1 2>/dev/null \
        | grep -F "$1" | tail -n1 \
        | jq -c '.input.attributes.request.http.headers // empty' 2>/dev/null
}

# probe_marker
# A query string unique to one test run. Gateway API path matches ignore the
# query, so it changes no route.
probe_marker() { echo "probe=$(date +%s%N)"; }
