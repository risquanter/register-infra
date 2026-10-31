#!/usr/bin/env bats
# ──────────────────────────────────────────────────────────────────────────────
# Regression tests: health probe reachability
#
# Verifies that all workloads pass Kubernetes health probes and that every probed
# workload in a mesh-enrolled namespace is covered by a rule admitting the kubelet
# probe source. Probe ports stay STRICT mTLS; the CiliumNetworkPolicy CIDR
# restriction is the only exception mechanism.
#
# These tests detect the common ambient-mode failure: a kubelet probe dropped
# under default-deny, causing CrashLoopBackOff.
#
# Prerequisites: kubectl, jq configured against a live cluster.
#
# Run:   bats tests/bats/health-probes.bats
# ──────────────────────────────────────────────────────────────────────────────

# ── Setup / helpers ───────────────────────────────────────────────────────────

setup() {
    :
}

# Source address ztunnel SNATs kubelet probes to, fixed by Istio.
PROBE_SNAT_CIDR="169.254.7.127/32"

# Namespaces this project owns. Workloads are derived from the cluster; the
# namespace set is a project decision and is the only list written out here.
PROJECT_NAMESPACES="register infra argocd"

# Names every probed container port in $1 that no CiliumNetworkPolicy admits the
# probe source to. Empty output means full coverage.
uncovered_probes() {
    local ns="$1" pods cnps
    pods=$(kubectl -n "$ns" get pods -o json 2>/dev/null || echo '{"items":[]}')
    cnps=$(kubectl -n "$ns" get cnp -o json 2>/dev/null || echo '{"items":[]}')

    echo "$pods" | jq -r --argjson cnps "$cnps" --arg cidr "$PROBE_SNAT_CIDR" --arg ns "$ns" '
        def port_num($c; $p):
            if ($p | type) == "number" then $p
            else ([$c.ports[]? | select(.name == $p) | .containerPort] | first)
            end;

        def sel_matches($sel; $labels):
            ($sel // {} | to_entries) | all($labels[.key] == .value);

        def admitted($labels; $port):
            any($cnps.items[];
                sel_matches(.spec.endpointSelector.matchLabels; $labels)
                and any(.spec.ingress[]?;
                        any(.fromCIDR[]?; . == $cidr)
                        and ( ((.toPorts // []) | length) == 0
                              or any((.toPorts // [])[].ports[]?;
                                     (.port | tonumber) == $port) )));

        .items[] as $pod
        | $pod.spec.containers[] as $c
        | ($c.livenessProbe, $c.readinessProbe, $c.startupProbe)
        | select(. != null)
        | (.httpGet.port // .tcpSocket.port // .grpc.port) as $p
        | select($p != null)
        | port_num($c; $p) as $port
        | select($port != null)
        | select(admitted($pod.metadata.labels // {}; $port) | not)
        | "\($ns)/\($pod.metadata.name) container=\($c.name) port=\($port)"
    ' 2>/dev/null | sort -u
}

# Helper: check that all pods with a given label are in Running phase and Ready.
pods_ready() {
    local ns="$1" label="$2"
    local pods_json
    pods_json=$(kubectl -n "$ns" get pods -l "$label" -o json 2>/dev/null || echo '{"items":[]}')

    # Must have at least one pod.
    local count
    count=$(echo "$pods_json" | jq '.items | length' 2>/dev/null || echo "0")
    [ "$count" -gt 0 ] || return 1

    # All pods must be Running phase.
    local not_running
    not_running=$(echo "$pods_json" | jq '[.items[] | select(.status.phase != "Running")] | length' 2>/dev/null || echo "999")
    [ "$not_running" -eq 0 ] || return 1

    # All containers must be Ready.
    local not_ready
    not_ready=$(echo "$pods_json" | jq '
        [.items[].status.containerStatuses[]? | select(.ready != true)] | length
    ' 2>/dev/null || echo "999")
    [ "$not_ready" -eq 0 ] || return 1
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 1: Pod readiness — all workloads must be Running + Ready
# ══════════════════════════════════════════════════════════════════════════════

# ASSURANCE-D1 (detective) — covers the ASSURANCE-P1* probe-admission rules in
# infra/k8s/network-policy/. An absent rule and a deliberate deny look identical
# from outside, so coverage is asserted over the whole population rather than a
# written list of workloads.
@test "1.1 ASSURANCE-D1: every probed pod in a mesh-enrolled namespace has a probe allow rule" {
    local ns_list uncovered
    ns_list=$(kubectl get ns -l istio.io/dataplane-mode=ambient \
        -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || echo "")
    [ -n "$ns_list" ] || skip "no mesh-enrolled namespace"

    uncovered=""
    for ns in $ns_list; do
        local found
        found=$(uncovered_probes "$ns")
        [ -z "$found" ] || uncovered="${uncovered}${found}"$'\n'
    done

    if [ -n "${uncovered//[$'\n\t ']/}" ]; then
        echo "probe ports with no rule admitting $PROBE_SNAT_CIDR:"
        echo "$uncovered"
        return 1
    fi
}

@test "1.2 all pods in the project namespaces are Running and Ready" {
    local checked=0 bad=""
    for ns in $PROJECT_NAMESPACES; do
        local pods count
        pods=$(kubectl -n "$ns" get pods -o json 2>/dev/null || echo '{"items":[]}')
        count=$(echo "$pods" | jq '.items | length')
        [ "$count" -gt 0 ] || continue
        checked=$((checked + count))
        local failing
        failing=$(echo "$pods" | jq -r --arg ns "$ns" '
            .items[]
            | select(.status.phase != "Running"
                     or ([.status.containerStatuses[]? | select(.ready != true)] | length) > 0)
            | "\($ns)/\(.metadata.name) phase=\(.status.phase)"
        ')
        [ -z "$failing" ] || bad="${bad}${failing}"$'\n'
    done

    [ "$checked" -gt 0 ] || skip "no workloads deployed"

    if [ -n "${bad//[$'\n\t ']/}" ]; then
        echo "pods not Running+Ready:"
        echo "$bad"
        return 1
    fi
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 2: Health endpoint responses — via exec (bypasses NetworkPolicy)
# ══════════════════════════════════════════════════════════════════════════════

@test "2.1 OPA health check passes (Kubernetes readiness condition)" {
    # OPA uses a scratch-based image with no shell — kubectl exec is not possible.
    # Instead, verify via the pod's readiness condition (kubelet probes port 8282).
    local ready
    ready=$(kubectl -n register get pods -l app.kubernetes.io/name=opa \
        -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    [ -n "$ready" ] || skip "no OPA pod"
    [ "$ready" = "True" ]
}

@test "2.2 register health check passes (Kubernetes readiness condition)" {
    # register uses a minimal JVM image — verify via kubelet readiness (port 8091).
    local ready
    ready=$(kubectl -n register get pods -l app.kubernetes.io/name=register \
        -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    [ -n "$ready" ] || skip "no register pod"
    [ "$ready" = "True" ]
}

@test "2.3 Keycloak health check passes (Kubernetes readiness condition)" {
    # Verify via kubelet readiness (probes port 9000).
    local ready
    ready=$(kubectl -n infra get pods -l app.kubernetes.io/name=keycloak \
        -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    [ -n "$ready" ] || skip "no Keycloak pod"
    [ "$ready" = "True" ]
}

@test "2.4 PostgreSQL pg_isready succeeds (exec probe, no network)" {
    local pod
    pod=$(kubectl -n infra get pods -l app.kubernetes.io/name=postgresql \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
    [ -n "$pod" ] || skip "no PostgreSQL pod"

    run kubectl -n infra exec "$pod" -- \
        pg_isready -U postgres -h 127.0.0.1 2>/dev/null
    [ "$status" -eq 0 ]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 3: Probe configuration integrity
# ══════════════════════════════════════════════════════════════════════════════

@test "3.1 register readinessProbe uses dedicated health port 8091" {
    local probe_port
    probe_port=$(kubectl -n register get pods -l app.kubernetes.io/name=register -o json 2>/dev/null | \
        jq -r '.items[0].spec.containers[0].readinessProbe.httpGet.port // empty' 2>/dev/null)
    [ -n "$probe_port" ] || skip "no register pod"
    [ "$probe_port" = "8091" ] || [ "$probe_port" = "health" ]
}

@test "3.2 OPA readinessProbe uses diagnostic port 8282" {
    local probe_port
    probe_port=$(kubectl -n register get pods -l app.kubernetes.io/name=opa -o json 2>/dev/null | \
        jq -r '.items[0].spec.containers[0].readinessProbe.httpGet.port // empty' 2>/dev/null)
    [ -n "$probe_port" ] || skip "no OPA pod"
    # Port may be numeric "8282" or named "http-diag" (both resolve to 8282).
    [[ "$probe_port" = "8282" || "$probe_port" = "http-diag" ]]
}

@test "3.3 Keycloak readinessProbe uses management port 9000" {
    local readiness_port
    readiness_port=$(kubectl -n infra get pods -l app.kubernetes.io/name=keycloak -o json 2>/dev/null | \
        jq -r '.items[0].spec.containers[0].readinessProbe.httpGet.port // empty' 2>/dev/null)
    [ -n "$readiness_port" ] || skip "no Keycloak pod"
    # The liveness probe shares the port; asserting readiness covers both.
    [ "$readiness_port" = "9000" ] || [ "$readiness_port" = "management" ]
}

# ══════════════════════════════════════════════════════════════════════════════
#  GROUP 4: Negative — health ports not exposed to external traffic
# ══════════════════════════════════════════════════════════════════════════════

@test "4.1 no Service exposes OPA diagnostic port 8282" {
    local ports
    ports=$(kubectl -n register get service opa -o jsonpath='{.spec.ports[*].port}' 2>/dev/null || echo "")
    # Port 8282 must NOT appear in the Service definition.
    [[ "$ports" != *"8282"* ]]
}

@test "4.2 no Service exposes register health port 8091" {
    local ports
    ports=$(kubectl -n register get service register -o jsonpath='{.spec.ports[*].port}' 2>/dev/null || echo "")
    [[ "$ports" != *"8091"* ]]
}

@test "4.3 no Service exposes Keycloak management port 9000" {
    local ports
    ports=$(kubectl -n infra get service keycloak -o jsonpath='{.spec.ports[*].port}' 2>/dev/null || echo "")
    [[ "$ports" != *"9000"* ]]
}
