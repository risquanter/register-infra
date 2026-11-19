# ── Conftest policy: combined/edge.rego ────────────────────────────────────────
# Checks that need every edge manifest at once. conftest passes them as one
# array of {path, contents} when run with --combine.
#
# Run: conftest test --combine --namespace combined \
#        -p tests/conftest/policy/combined infra/k8s/gateway/
# ──────────────────────────────────────────────────────────────────────────────
package combined

import rego.v1

docs := [d.contents | d := input[_]]

# Envoy Gateway applies the oldest of two SecurityPolicies that name one route
# and marks the other Conflicted, so a second policy's checks do not run.
deny contains msg if {
	route := docs[_]
	route.kind == "HTTPRoute"
	n := count([p |
		p := docs[_]
		p.kind == "SecurityPolicy"
		p.spec.targetRefs[_].name == route.metadata.name
	])
	n != 1
	msg := sprintf("HTTPRoute '%s' is named by %d SecurityPolicies — it must be named by exactly one", [route.metadata.name, n])
}

# Every Gateway has a ClientTrafficPolicy that removes the identity headers.
deny contains msg if {
	gw := docs[_]
	gw.kind == "Gateway"
	not header_removal_targets(gw.metadata.name)
	msg := sprintf("Gateway '%s' has no ClientTrafficPolicy removing x-user-id, x-user-email and x-user-roles", [gw.metadata.name])
}

header_removal_targets(name) if {
	ctp := docs[_]
	ctp.kind == "ClientTrafficPolicy"
	ctp.spec.targetRefs[_].name == name
	removed := {lower(h) | h := ctp.spec.headers.earlyRequestHeaders.remove[_]}
	{"x-user-id", "x-user-email", "x-user-roles"} - removed == set()
}

# A SecurityPolicy that names a Service in another namespace needs a
# ReferenceGrant there. Without one the backend does not resolve, and with
# failOpen: false every request on the route is refused (ADR-INFRA-002 §4).
deny contains msg if {
	p := docs[_]
	p.kind == "SecurityPolicy"
	ref := p.spec.extAuth.grpc.backendRefs[_]
	target_ns := object.get(ref, "namespace", p.metadata.namespace)
	target_ns != p.metadata.namespace
	not reference_granted(p.metadata.namespace, target_ns, ref.name)
	msg := sprintf("SecurityPolicy '%s' names Service %s/%s and no ReferenceGrant in %s permits it", [p.metadata.name, target_ns, ref.name, target_ns])
}

reference_granted(from_ns, to_ns, name) if {
	grant := docs[_]
	grant.kind == "ReferenceGrant"
	grant.metadata.namespace == to_ns
	from := grant.spec.from[_]
	from.group == "gateway.envoyproxy.io"
	from.kind == "SecurityPolicy"
	from.namespace == from_ns
	to := grant.spec.to[_]
	to.group == ""
	to.kind == "Service"
	object.get(to, "name", name) == name
}
