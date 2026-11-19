#!/usr/bin/env bats
# ──────────────────────────────────────────────────────────────────────────────
# Regression tests: which backend the edge proxy sends a request to
#
# The edge sends API calls to the register server and everything else to the
# frontend (ADR-INFRA-007 §2). The list of API paths also exists in the
# frontend image's nginx configuration, which Docker Compose uses; group 1
# fails when the two lists differ. Group 4 checks that the SPA's own files load
# without a token (ADR-INFRA-007 §3).
#
# Prerequisites: kubectl configured against a live cluster; the edge reachable
# at INGRESS.
#
# Run:   bats tests/bats/edge-routing.bats
# ──────────────────────────────────────────────────────────────────────────────

setup() {
    INGRESS="${INGRESS:-https://localhost:8443}"
    # 22 characters of [A-Za-z0-9_-]: the shape of a workspace key, so register
    # decodes it and answers that no workspace holds it.
    PROBE_KEY="AAAAAAAAAAAAAAAAAAAAAA"
}

require_ingress() {
    curl -sk --connect-timeout 5 -o /dev/null "${INGRESS}/health" 2>/dev/null \
        || skip "edge not reachable at ${INGRESS}"
}

# nginx_api_paths — the paths the frontend image's nginx proxies to register.
nginx_api_paths() {
    kubectl -n register exec deploy/frontend -- cat /tmp/nginx.conf 2>/dev/null \
        | sed -n 's/^[[:space:]]*location[[:space:]][[:space:]]*\(\/[^[:space:]{]*\).*/\1/p' \
        | grep -v -x '/' | sort -u
}

# edge_register_paths — the path values of every route rule whose backend is register.
edge_register_paths() {
    kubectl -n register get httproute -o json 2>/dev/null | jq -r '
        .items[].spec.rules[]
        | select(any(.backendRefs[]?; .name == "register"))
        | .matches[].path.value' | sort -u
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 1: the edge and the frontend image agree on the API paths
# ══════════════════════════════════════════════════════════════════════════════

@test "1.1 every API path in the frontend's nginx configuration is routed to register (check V-20)" {
    local nginx edge missing
    nginx=$(nginx_api_paths)
    [ -n "$nginx" ] || skip "could not read /tmp/nginx.conf from the frontend pod"
    edge=$(edge_register_paths)
    missing=$(comm -23 <(echo "$nginx") <(echo "$edge"))
    # A path listed here reaches nginx in the cluster, and nginx cannot reach register.
    [ -z "$missing" ] || { echo "routed to the frontend, proxied by nginx: $missing" >&2; false; }
}

@test "1.2 every path the edge routes to register is an API path in the frontend's nginx configuration" {
    local nginx edge extra
    nginx=$(nginx_api_paths)
    [ -n "$nginx" ] || skip "could not read /tmp/nginx.conf from the frontend pod"
    edge=$(edge_register_paths)
    extra=$(comm -13 <(echo "$nginx") <(echo "$edge"))
    # A path listed here behaves differently in Docker Compose, where nginx serves it.
    [ -z "$extra" ] || { echo "routed to register, served by nginx in Compose: $extra" >&2; false; }
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 2: the Accept rule on capability URLs
# ══════════════════════════════════════════════════════════════════════════════

@test "2.1 a browser opening /w/… gets the SPA shell" {
    require_ingress
    local body
    body=$(curl -sk --max-time 10 -H 'Accept: text/html,application/xhtml+xml,*/*;q=0.8' \
        "${INGRESS}/w/${PROBE_KEY}" 2>/dev/null || echo "")
    echo "$body" | grep -qi '<html'
}

@test "2.2 a call to /w/… without text/html reaches register, not nginx" {
    require_ingress
    local type
    type=$(curl -sk --max-time 10 -o /dev/null -w '%{content_type}' \
        -H 'Accept: application/json' -H 'X-Branch: main' \
        "${INGRESS}/w/${PROBE_KEY}/risk-trees" 2>/dev/null || echo "")
    # Register answers an unknown key with a JSON error body. nginx would
    # answer with HTML, or with a 502 once Cilium drops its connection.
    [[ "$type" == application/json* ]]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 3: the frontend cannot reach register
# ══════════════════════════════════════════════════════════════════════════════

@test "3.1 the frontend pod's connection to register is dropped" {
    run kubectl -n register exec deploy/frontend -- \
        wget -q -T 5 -O /dev/null http://register.register.svc.cluster.local:8090/health
    # busybox wget exits non-zero on a timeout; register would answer /health.
    [ "$status" -ne 0 ]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 4: the SPA's own files need no token
# ══════════════════════════════════════════════════════════════════════════════

@test "4.1 the SPA shell and /config.json load without a token" {
    require_ingress
    [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "${INGRESS}/")" = "200" ]
    [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "${INGRESS}/config.json")" = "200" ]
}

@test "4.2 every bundle the shell names under /assets/ loads without a token" {
    require_ingress
    local assets a
    assets=$(curl -sk --max-time 10 "${INGRESS}/" | grep -o '/assets/[^"]*' | sort -u)
    [ -n "$assets" ] || skip "the shell names no /assets/ file"
    for a in $assets; do
        [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "${INGRESS}${a}")" = "200" ] \
            || { echo "not served without a token: $a" >&2; false; }
    done
}

@test "4.3 a request other than GET to / still needs a token" {
    require_ingress
    [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 -X POST "${INGRESS}/")" = "401" ]
}
