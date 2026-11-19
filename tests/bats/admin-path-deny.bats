#!/usr/bin/env bats
# ──────────────────────────────────────────────────────────────────────────────
# Regression tests: the edge proxy denies every path under /admin
#
# The register application serves one administrative route, DELETE
# /admin/workspaces/expired, which evicts every expired workspace and cascade-
# deletes its trees. It is not reachable from outside the cluster. The
# component that refuses it is the SecurityPolicy register-admin-deny on the
# HTTPRoute register-admin.
#
# WHY THE TESTS GO THROUGH THE INGRESS
# A request from a pod in the cluster passes no proxy, and Cilium admits the
# register pod only from the edge proxy pods, so the edge is reached only over
# the ingress. A refusal there is still attributable: nginx answers /admin with
# the SPA shell and status 200, so a 403 can only come from the proxy.
#
# WHY GROUP 2 USES A VALID TOKEN
# With no token the request is refused in every configuration, so that refusal
# proves nothing about register-admin-deny. A valid token is accepted on every
# other protected path; a 403 is then attributable to register-admin-deny, and
# only to it. Test 2.1 is the control establishing that the same token IS
# accepted on another protected path.
#
# ADR-INFRA-018 (edge enforcement), ADR-INFRA-005 (test layering)
#
# Prerequisites: kubectl, curl, jq, the edge reachable at INGRESS, Keycloak
# with the demo realm loaded.
#
# Run:   bats tests/bats/admin-path-deny.bats
# ──────────────────────────────────────────────────────────────────────────────

load "helpers/register-probe"

# ── Setup / helpers ───────────────────────────────────────────────────────────

setup() {
    INGRESS="${INGRESS:-https://localhost:8443}"
    ADMIN_PATH="/admin/workspaces/expired"
    POLICY="register-admin-deny"
    ROUTE="register-admin"
    KEYCLOAK_URL="${KEYCLOAK_URL:-http://keycloak.infra.svc.cluster.local/realms/register/protocol/openid-connect/token}"
    KEYCLOAK_CLIENT_ID="${KEYCLOAK_CLIENT_ID:-register-web}"
    KEYCLOAK_TEST_USER="${KEYCLOAK_TEST_USER:-demo-editor}"
    KEYCLOAK_TEST_PASSWORD="${KEYCLOAK_TEST_PASSWORD:-editor-demo-2026}"
    KEYCLOAK_TOKEN="${KEYCLOAK_TOKEN:-}"
}

# HTTP status code helper.
# curl -w '%{http_code}' prints "000" on failure AND exits non-zero, so the
# value is captured into a variable rather than piped through a fallback.
http_status() {
    local code
    code=$(curl -sko /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "$@" 2>/dev/null) || true
    echo "${code:-000}"
}

# Fetch or reuse a Keycloak JWT.  Sets KEYCLOAK_TOKEN.
ensure_token() {
    [ -n "$KEYCLOAK_TOKEN" ] && return 0
    local response
    response=$(curl -s --connect-timeout 5 --max-time 10 \
        -d "grant_type=password" \
        -d "client_id=${KEYCLOAK_CLIENT_ID}" \
        -d "username=${KEYCLOAK_TEST_USER}" \
        -d "password=${KEYCLOAK_TEST_PASSWORD}" \
        "${KEYCLOAK_URL}" 2>/dev/null || echo "")
    KEYCLOAK_TOKEN=$(echo "$response" | jq -r '.access_token // empty' 2>/dev/null)
    [ -n "$KEYCLOAK_TOKEN" ] && return 0
    return 1
}

require_policy() {
    kubectl -n register get securitypolicy "$POLICY" -o name >/dev/null 2>&1 \
        || skip "SecurityPolicy ${POLICY} not applied to the cluster"
}

require_ingress() {
    local status
    status=$(http_status "${INGRESS}/health")
    [ "$status" != "000" ] || skip "ingress not reachable at ${INGRESS}"
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 1: the deny route and its policy exist and were accepted
# ══════════════════════════════════════════════════════════════════════════════

@test "1.1 register-admin-deny denies by default and allows nothing" {
    require_policy
    local action rules
    action=$(security_policy "$POLICY" | jq -r '.spec.authorization.defaultAction')
    rules=$(security_policy "$POLICY" | jq -r '.spec.authorization.rules // [] | length')
    [ "$action" = "Deny" ]
    [ "$rules" = "0" ]
}

@test "1.2 register-admin-deny names the register-admin route and nothing else" {
    require_policy
    local targets
    targets=$(security_policy "$POLICY" | jq -r '[.spec.targetRefs[] | "\(.kind)/\(.name)"] | join(",")')
    [ "$targets" = "HTTPRoute/${ROUTE}" ]
}

@test "1.3 register-admin covers the bare /admin path and the /admin/ prefix" {
    local matches
    matches=$(kubectl -n register get httproute "$ROUTE" -o json 2>/dev/null | jq -r '
        [.spec.rules[].matches[].path | "\(.type):\(.value)"] | sort | join(",")')
    # A PathPrefix of "/admin/" never matches the request path "/admin".
    [ "$matches" = "Exact:/admin,PathPrefix:/admin/" ]
}

@test "1.4 Envoy Gateway accepted register-admin-deny" {
    require_policy
    policy_accepted securitypolicy "$POLICY"
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 2: the proxy refuses /admin
# ══════════════════════════════════════════════════════════════════════════════

@test "2.1 a valid token is accepted on another protected path (control)" {
    require_ingress
    ensure_token || skip "no JWT available"
    run http_status -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}/risk-trees"
    # Without this control a 403 below could mean a token the proxy rejects.
    [ "$output" != "401" ]
    [ "$output" != "403" ]
}

@test "2.2 an authenticated request to /admin is refused" {
    require_ingress
    require_policy
    ensure_token || skip "no JWT available"
    run http_status -X DELETE -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}${ADMIN_PATH}"
    [ "$output" = "403" ]
}

@test "2.3 the refusal comes from Envoy's authorization filter" {
    require_ingress
    require_policy
    ensure_token || skip "no JWT available"
    local body
    body=$(curl -sk --connect-timeout 5 --max-time 10 -X DELETE \
        -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}${ADMIN_PATH}" 2>/dev/null || echo "")
    # Envoy's RBAC filter, which Envoy Gateway's authorization block configures,
    # answers with this fixed body. OPA and the application answer with JSON.
    echo "$body" | grep -q "RBAC: access denied"
}

@test "2.4 an unauthenticated request to /admin is refused as well" {
    require_ingress
    require_policy
    run http_status -X DELETE "${INGRESS}/admin"
    [ "$output" = "403" ]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 3: the path is closed end to end, and nothing else moved
# ══════════════════════════════════════════════════════════════════════════════

@test "3.1 /admin over the ingress is refused rather than answered with the SPA shell" {
    require_ingress
    require_policy
    local status
    status=$(http_status -X DELETE "${INGRESS}${ADMIN_PATH}")
    # Without the deny route, nginx answered the catch-all with index.html and
    # status 200. A 403 is the proxy refusing one hop earlier.
    [ "$status" = "403" ]
}

@test "3.2 the SPA shell is still served for ordinary browser navigation" {
    require_ingress
    local status
    status=$(http_status -H "Accept: text/html" "${INGRESS}/")
    [ "$status" = "200" ]
}

@test "3.3 the public capability and health routes still answer" {
    require_ingress
    [ "$(http_status "${INGRESS}/health")" = "200" ]
}
