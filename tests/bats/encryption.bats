#!/usr/bin/env bats
# ──────────────────────────────────────────────────────────────────────────────
# Regression tests: encryption and datapath of the cluster network
#
# Cilium replaces kube-proxy, and its WireGuard setting is on (ADR-INFRA-018).
# WireGuard encrypts only traffic between nodes. The cluster has one node, so
# it encrypts no connection and is not a security control.
#
# Prerequisites: kubectl configured against a live cluster.
#
# Run:   bats tests/bats/encryption.bats
# ──────────────────────────────────────────────────────────────────────────────

# cilium_dbg <args…> runs the Cilium agent's own diagnostic command.
cilium_dbg() {
    kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg "$@" 2>/dev/null
}

@test "1.1 Cilium's WireGuard setting is on (check V-8)" {
    cilium_dbg encrypt status | grep -q 'Encryption: *Wireguard'
}

@test "1.2 Cilium replaces kube-proxy (check V-6)" {
    cilium_dbg status | grep -Eq 'KubeProxyReplacement: *True'
}

@test "1.3 no Istio control plane or data plane remains" {
    run kubectl get namespace istio-system
    [[ "$output" == *'"istio-system" not found'* ]]
    crds="$(kubectl get crd -o name)"
    [ -z "$(grep '\.istio\.io$' <<<"$crds")" ]
}

@test "1.4 no namespace carries the ambient enrollment label" {
    enrolled="$(kubectl get ns -l istio.io/dataplane-mode -o name)"
    [ -z "$enrolled" ]
}
