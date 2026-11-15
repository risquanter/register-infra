# ── Conftest policy: ciliumnetworkpolicy.rego ──────────────────────────────────
# Verifies the shape of the CiliumNetworkPolicies that admit kubelet health
# probes, and the single exception for world ingress.
#
# In Istio ambient mode, ztunnel rewrites a kubelet probe's source to the
# link-local address 169.254.7.127. A health-check policy admits that address
# and no other source. A health-check policy that selects every pod in its
# namespace lists no ports, so a probe on any port of any pod is admitted, and
# it switches off Cilium's default-deny, so it admits without denying anything
# (ADR-INFRA-004 §4).
#
# Run: conftest test infra/k8s/network-policy/ -p tests/conftest/policy/
# ──────────────────────────────────────────────────────────────────────────────
package main

import rego.v1

# A health-check policy admits only the probe source address.
deny contains msg if {
	is_healthcheck
	ingress_rule := input.spec.ingress[_]
	cidrs := {c | c := ingress_rule.fromCIDR[_]}
	not "169.254.7.127/32" in cidrs
	msg := sprintf("CiliumNetworkPolicy '%s' healthcheck does not restrict source to 169.254.7.127/32 (ztunnel SNAT)", [input.metadata.name])
}

# A namespace-wide health-check policy lists no ports. A port list makes a
# probe on an unlisted port fail, and the omission shows only as a crash loop.
deny contains msg if {
	is_namespace_healthcheck
	input.spec.ingress[_].toPorts
	msg := sprintf("CiliumNetworkPolicy '%s' selects every pod in its namespace and lists ports — it must admit the probe address on every port (ADR-INFRA-004 §4)", [input.metadata.name])
}

# A namespace-wide health-check policy imposes no default-deny of its own.
deny contains msg if {
	is_namespace_healthcheck
	not admits_without_denying
	msg := sprintf("CiliumNetworkPolicy '%s' selects every pod in its namespace without enableDefaultDeny false for ingress and egress — it would put the whole namespace under default-deny (ADR-INFRA-004 §4)", [input.metadata.name])
}

is_healthcheck if {
	input.kind == "CiliumNetworkPolicy"
	contains(input.metadata.name, "healthcheck")
}

is_namespace_healthcheck if {
	is_healthcheck
	input.spec.endpointSelector == {}
}

admits_without_denying if {
	input.spec.enableDefaultDeny.ingress == false
	input.spec.enableDefaultDeny.egress == false
}

# No CiliumNetworkPolicy may use fromEntities: world — with exactly one
# documented exception: the ingress Gateway front door (ADR-INFRA-013 §3).
# The exception is narrow on purpose: it must carry the canonical name, select
# only the Gateway pod (gateway-name label), and admit port 443 and nothing
# else. Any other world-ingress rule — or a loosened version of this one —
# still fails.
deny contains msg if {
	input.kind == "CiliumNetworkPolicy"
	entity := input.spec.ingress[_].fromEntities[_]
	entity == "world"
	not is_gateway_front_door
	msg := sprintf("CiliumNetworkPolicy '%s' uses fromEntities: world — only the ingress Gateway front door may (ADR-INFRA-013 §3: gateway-name selector + port 443 only)", [input.metadata.name])
}

is_gateway_front_door if {
	input.metadata.name == "allow-ingress-gateway-from-world"

	# Must select the Gateway pod specifically, never the whole namespace.
	input.spec.endpointSelector.matchLabels["gateway.networking.k8s.io/gateway-name"]

	# All ports admitted from world must be exactly {443}.
	ports := {p.port | p := input.spec.ingress[_].toPorts[_].ports[_]}
	ports == {"443"}
}
