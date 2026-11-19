#!/usr/bin/env bats
# ──────────────────────────────────────────────────────────────────────────────
# Regression tests: identity header security invariants
#
# Verifies the defence layers that protect x-user-id from forgery: removal of
# client-sent identity headers at the Gateway, token validation, header
# injection from the validated token, and Cilium admitting the application only
# from the edge proxy (ADR-INFRA-018, ADR-INFRA-007 §1).
#
# Prerequisites: kubectl, curl, jq configured against a live cluster.
# Optional: KEYCLOAK_TOKEN or test user credentials for Group 3.
#
# Run via wrapper for strict skip semantics:
#   ./tests/run-regression.sh              # exit 2 on skips
#   ./tests/run-regression.sh --allow-skip # skips OK (feature branch)
#
# Or run directly:
#   bats tests/bats/header-security.bats
# ──────────────────────────────────────────────────────────────────────────────

load "helpers/register-probe"

# ── Setup / helpers ───────────────────────────────────────────────────────────

setup() {
    INGRESS="${INGRESS:-https://localhost:8443}"
    KEYCLOAK_URL="${KEYCLOAK_URL:-http://keycloak.infra.svc.cluster.local/realms/register/protocol/openid-connect/token}"
    KEYCLOAK_CLIENT_ID="${KEYCLOAK_CLIENT_ID:-register-web}"
    KEYCLOAK_TEST_USER="${KEYCLOAK_TEST_USER:-demo-editor}"
    KEYCLOAK_TEST_PASSWORD="${KEYCLOAK_TEST_PASSWORD:-editor-demo-2026}"
    KEYCLOAK_TOKEN="${KEYCLOAK_TOKEN:-}"
}

# HTTP status code helper (body discarded). -k because the certificate is
# issued by the selfsigned-local ClusterIssuer.
# NOTE: curl -w '%{http_code}' outputs "000" on failure AND exits non-zero.
# Using || echo "000" would append a second "000" → "000000".
# Capture in a variable and default to "000" if empty.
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

# Require a reachable ingress (any status != 000).
require_ingress() {
    local status
    status=$(http_status "${INGRESS}/health")
    [ "$status" != "000" ] || skip "ingress not reachable at ${INGRESS}"
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 1: Edge resources accepted by Envoy Gateway
# ══════════════════════════════════════════════════════════════════════════════

@test "1.1 the Gateway is programmed" {
    local programmed
    programmed=$(kubectl -n register get gateway register-ingress \
        -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || echo "")
    [ "$programmed" = "True" ]
}

@test "1.2 the ClientTrafficPolicy removing identity headers is accepted" {
    policy_accepted clienttrafficpolicy register-strip-identity-headers
}

@test "1.3 every SecurityPolicy is accepted, none conflicted (check V-12)" {
    local p
    for p in register-static register-public register-authenticated register-admin-deny; do
        policy_accepted securitypolicy "$p" || { echo "not accepted: $p" >&2; false; }
    done
}

@test "1.4 the Gateway takes its filter order from EnvoyProxy register-proxy" {
    local kind name
    kind=$(kubectl -n register get gateway register-ingress \
        -o jsonpath='{.spec.infrastructure.parametersRef.kind}' 2>/dev/null || echo "")
    name=$(kubectl -n register get gateway register-ingress \
        -o jsonpath='{.spec.infrastructure.parametersRef.name}' 2>/dev/null || echo "")
    [ "$kind" = "EnvoyProxy" ]
    [ "$name" = "register-proxy" ]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 2: Unauthenticated request behaviour
# ══════════════════════════════════════════════════════════════════════════════

@test "2.1 /health returns 200 without JWT (public route)" {
    require_ingress
    run http_status "${INGRESS}/health"
    [ "$output" = "200" ]
}

@test "2.2 authenticated route rejects request without JWT" {
    require_ingress
    run http_status "${INGRESS}/api/test-auth-required"
    [[ "$output" =~ ^(401|403)$ ]]
}

@test "2.3 forged x-user-id without JWT does not grant access" {
    require_ingress
    run http_status \
        -H "x-user-id: 00000000-0000-0000-0000-000000000001" \
        "${INGRESS}/api/test-auth-required"
    [[ "$output" =~ ^(401|403)$ ]]
}

@test "2.4 forged x-user-id on public route is stripped, not denied (C1 guard)" {
    require_ingress
    run http_status -H "x-user-id: forged-value" "${INGRESS}/health"
    # Must be 200, not 403. A 403 here means a Deny rule matches an identity
    # header, which the token filter sets on every authenticated request.
    [ "$output" = "200" ]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 3: Authenticated request behaviour
# ══════════════════════════════════════════════════════════════════════════════

@test "3.1 valid JWT is accepted on authenticated route" {
    require_ingress
    ensure_token || skip "no JWT available (set KEYCLOAK_TOKEN or configure test user)"
    run http_status \
        -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" \
        "${INGRESS}/api/test-auth-required"
    # 200 = app handled it; 404 = app reached, route not found (auth still passed)
    [[ "$output" =~ ^(200|404)$ ]]
}

@test "3.2 valid JWT + forged x-user-id passes — header stripped, not denied (C1 regression)" {
    require_ingress
    ensure_token || skip "no JWT available"
    run http_status \
        -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" \
        -H "x-user-id: forged-should-be-stripped" \
        "${INGRESS}/api/test-auth-required"
    # A Deny rule on an identity header would return 403 here.
    [[ "$output" =~ ^(200|404)$ ]]
}

@test "3.3 tampered JWT is rejected" {
    require_ingress
    run http_status \
        -H "Authorization: Bearer eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJmYWtlIiwiZXhwIjoxfQ.invalid" \
        "${INGRESS}/api/test-auth-required"
    [[ "$output" =~ ^(401|403)$ ]]
}

@test "3.4 the forwarded x-user-id is the token's sub, not the forged value" {
    require_ingress
    ensure_token || skip "no JWT available"
    local marker headers jwt_sub
    marker=$(probe_marker)
    http_status -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" \
        -H "x-user-id: forged-should-be-stripped" "${INGRESS}/risk-trees?${marker}" >/dev/null
    headers=$(opa_headers_for "$marker")
    [ -n "$headers" ] || skip "no OPA decision log entry for the request"
    jwt_sub=$(echo "$KEYCLOAK_TOKEN" | cut -d. -f2 | base64 -d 2>/dev/null | jq -r '.sub // empty')
    [ "$(echo "$headers" | jq -r '."x-user-id" // empty')" = "$jwt_sub" ]
}

@test "3.5 the raw token is not forwarded upstream (check V-14)" {
    require_ingress
    ensure_token || skip "no JWT available"
    local marker headers
    marker=$(probe_marker)
    http_status -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}/risk-trees?${marker}" >/dev/null
    headers=$(opa_headers_for "$marker")
    [ -n "$headers" ] || skip "no OPA decision log entry for the request"
    # register ADR-012 §6: the application receives the identity headers, never
    # the bearer token they were taken from.
    [ "$(echo "$headers" | jq -r '.authorization // empty')" = "" ]
}

@test "3.6 a valid token on a public path still yields x-user-id (check V-13)" {
    require_ingress
    ensure_token || skip "no JWT available"
    local marker headers jwt_sub
    marker=$(probe_marker)
    http_status -H "Authorization: Bearer ${KEYCLOAK_TOKEN}" "${INGRESS}/workspaces?${marker}" >/dev/null
    headers=$(opa_headers_for "$marker")
    [ -n "$headers" ] || skip "no OPA decision log entry for the request"
    jwt_sub=$(echo "$KEYCLOAK_TOKEN" | cut -d. -f2 | base64 -d 2>/dev/null | jq -r '.sub // empty')
    [ "$(echo "$headers" | jq -r '."x-user-id" // empty')" = "$jwt_sub" ]
}

@test "3.7 a tampered token on a public path is rejected, not ignored" {
    require_ingress
    run http_status \
        -H "Authorization: Bearer eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJmYWtlIiwiZXhwIjoxfQ.invalid" \
        "${INGRESS}/workspaces"
    # jwt.optional admits a missing token, never an invalid one.
    [ "$output" = "401" ]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 4: Network layer isolation
# ══════════════════════════════════════════════════════════════════════════════

@test "4.1 direct pod access is blocked by NetworkPolicy" {
    local pod_ip
    pod_ip=$(kubectl -n register get pods -l app.kubernetes.io/name=register \
        -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || echo "")
    [ -n "$pod_ip" ] || skip "no register app pod found"

    # From outside the cluster the pod IP is not routable — timeout expected.
    # From inside (CI runner in cluster), NetworkPolicy blocks it.
    run curl -so /dev/null -w '%{http_code}' \
        --connect-timeout 3 --max-time 5 \
        "http://${pod_ip}:8080/health"
    # 000 = timeout/refused (blocked).  200 = NetworkPolicy not enforced.
    [ "$output" = "000" ]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 5: Edge resource integrity
# ══════════════════════════════════════════════════════════════════════════════

@test "5.1 the authenticated route's token provider names the issuer" {
    local issuer
    issuer=$(security_policy register-authenticated | jq -r '.spec.jwt.providers[0].issuer // empty')
    [ "$issuer" = "http://keycloak.infra.svc.cluster.local/realms/register" ]
}

@test "5.2 both token providers map sub to x-user-id" {
    local p
    for p in register-public register-authenticated; do
        security_policy "$p" | jq -e '
            .spec.jwt.providers[0].claimToHeaders[]
            | select(.claim == "sub" and .header == "x-user-id")' >/dev/null \
            || { echo "no sub mapping: $p" >&2; false; }
    done
}

@test "5.3 the ClientTrafficPolicy removes all three identity headers" {
    local removed
    removed=$(kubectl -n register get clienttrafficpolicy register-strip-identity-headers \
        -o jsonpath='{.spec.headers.earlyRequestHeaders.remove[*]}' 2>/dev/null || echo "")
    [[ " $removed " == *" x-user-id "* ]]
    [[ " $removed " == *" x-user-email "* ]]
    [[ " $removed " == *" x-user-roles "* ]]
}

@test "5.4 no Deny authorization rule names an identity header (C1 guard)" {
    local hits
    hits=$(kubectl -n register get securitypolicy -o json 2>/dev/null | jq -r '
        [.items[].spec.authorization.rules[]? | select(.action == "Deny")
         | tostring | ascii_downcase
         | select(test("x-user-(id|email|roles)"))] | length')
    [ "${hits:-0}" = "0" ]
}

@test "5.5 both OPA-calling policies fail closed" {
    local p
    for p in register-public register-authenticated; do
        [ "$(security_policy "$p" | jq -r '.spec.extAuth.failOpen')" = "false" ] \
            || { echo "not fail-closed: $p" >&2; false; }
    done
}
