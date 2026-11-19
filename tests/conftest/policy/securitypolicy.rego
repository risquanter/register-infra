# ── Conftest policy: securitypolicy.rego ───────────────────────────────────────
# Verifies the Envoy Gateway SecurityPolicy resources that carry the edge's
# token check, path authorization and OPA call (ADR-INFRA-018).
#
# Run: conftest test infra/k8s/gateway/ -p tests/conftest/policy/
# ──────────────────────────────────────────────────────────────────────────────
package main

import rego.v1

# A SecurityPolicy names exactly one HTTPRoute, so every check a path receives
# is stated on the route that serves it.
deny contains msg if {
	input.kind == "SecurityPolicy"
	refs := object.get(input.spec, "targetRefs", [])
	count(refs) != 1
	msg := sprintf("SecurityPolicy '%s' must name exactly one target, found %d", [input.metadata.name, count(refs)])
}

deny contains msg if {
	input.kind == "SecurityPolicy"
	ref := input.spec.targetRefs[_]
	ref.kind != "HTTPRoute"
	msg := sprintf("SecurityPolicy '%s' targets a %s — it must target an HTTPRoute", [input.metadata.name, ref.kind])
}

# A token provider without audiences accepts a token issued to any client of
# the realm.
deny contains msg if {
	input.kind == "SecurityPolicy"
	provider := input.spec.jwt.providers[_]
	count(object.get(provider, "audiences", [])) == 0
	msg := sprintf("SecurityPolicy '%s' provider '%s' has no audiences — vulnerable to token confusion", [input.metadata.name, provider.name])
}

# The application reads the caller's identity from x-user-id, written from the
# token's sub claim (register ADR-012 §5).
deny contains msg if {
	input.kind == "SecurityPolicy"
	provider := input.spec.jwt.providers[_]
	not maps_sub_to_user_id(provider)
	msg := sprintf("SecurityPolicy '%s' provider '%s' does not map claim 'sub' to header 'x-user-id'", [input.metadata.name, provider.name])
}

maps_sub_to_user_id(provider) if {
	mapping := provider.claimToHeaders[_]
	mapping.claim == "sub"
	mapping.header == "x-user-id"
}

# OPA reads the roles the token filter writes. An OPA call on a route with no
# token check would see only what the client sent.
deny contains msg if {
	input.kind == "SecurityPolicy"
	input.spec.extAuth
	not input.spec.jwt
	msg := sprintf("SecurityPolicy '%s' calls OPA without a jwt block — OPA would see no validated identity", [input.metadata.name])
}

# OPA unreachable must mean 403, never allow (ADR-INFRA-002).
deny contains msg if {
	input.kind == "SecurityPolicy"
	input.spec.extAuth
	object.get(input.spec.extAuth, "failOpen", null) != false
	msg := sprintf("SecurityPolicy '%s' extAuth must set failOpen: false explicitly (ADR-INFRA-002)", [input.metadata.name])
}

# OPA runs in opa-system, apart from the application (ADR-INFRA-002 §4). A
# reference to any other backend sends the authorization call somewhere else.
deny contains msg if {
	input.kind == "SecurityPolicy"
	ref := input.spec.extAuth.grpc.backendRefs[_]
	not is_opa_in_opa_system(ref)
	msg := sprintf("SecurityPolicy '%s' calls %v for external authorization — it must call the Service opa in opa-system on port 9191 (ADR-INFRA-002 §4)", [input.metadata.name, ref])
}

is_opa_in_opa_system(ref) if {
	ref.name == "opa"
	ref.namespace == "opa-system"
	ref.port == 9191
}

deny contains msg if {
	input.kind == "SecurityPolicy"
	input.spec.authorization
	object.get(input.spec.authorization, "defaultAction", "") != "Deny"
	msg := sprintf("SecurityPolicy '%s' authorization must set defaultAction: Deny", [input.metadata.name])
}

# An Allow rule with no token principal admits anonymous callers.
deny contains msg if {
	input.kind == "SecurityPolicy"
	rule := input.spec.authorization.rules[_]
	rule.action == "Allow"
	not rule.principal.jwt
	not is_static_route_policy
	msg := sprintf("SecurityPolicy '%s' rule '%s' allows without a jwt principal", [input.metadata.name, rule.name])
}

# The static route serves the SPA's own build files to callers with no token
# (ADR-INFRA-007 §3). Its policy is the one that admits them, and it carries
# no token check and no OPA call.
is_static_route_policy if {
	input.spec.targetRefs[_].name == "register-static"
	not input.spec.jwt
	not input.spec.extAuth
}

# The token filter writes the identity headers before authorization runs, so a
# Deny rule on one of them matches every authenticated request.
identity_headers := {"x-user-id", "x-user-email", "x-user-roles"}

deny contains msg if {
	input.kind == "SecurityPolicy"
	rule := input.spec.authorization.rules[_]
	rule.action == "Deny"
	walk(rule, [_, value])
	is_string(value)
	lower(value) in identity_headers
	msg := sprintf("SecurityPolicy '%s' rule '%s' denies on identity header '%s', which the token filter sets on every authenticated request", [input.metadata.name, rule.name, value])
}
