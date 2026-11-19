# ── Conftest policy: httproute.rego ────────────────────────────────────────────
# Verifies the HTTPRoutes that divide the edge's paths into the SPA's files,
# public, denied and authenticated (ADR-INFRA-007 §3, ADR-INFRA-018).
#
# Run: conftest test infra/k8s/gateway/ -p tests/conftest/policy/
# ──────────────────────────────────────────────────────────────────────────────
package main

import rego.v1

# The public route serves exactly these paths. A wider match would serve a
# protected path with no token required.
public_matches := {
	{"type": "PathPrefix", "value": "/w/"},
	{"type": "Exact", "value": "/workspaces"},
	{"type": "Exact", "value": "/health"},
}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-public"
	match := input.spec.rules[_].matches[_]
	not match.path in public_matches
	msg := sprintf("HTTPRoute register-public matches %v, which is not one of the public paths %v", [match.path, public_matches])
}

# The denied route covers the bare path and the prefix. A PathPrefix of
# "/admin/" does not match the request path "/admin".
deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-admin"
	paths := {m.path | m := input.spec.rules[_].matches[_]}
	required := {{"type": "Exact", "value": "/admin"}, {"type": "PathPrefix", "value": "/admin/"}}
	missing := required - paths
	count(missing) > 0
	msg := sprintf("HTTPRoute register-admin is missing the matches %v", [missing])
}

# Each rule sends to the file server or to the API server (ADR-INFRA-007 §2).
allowed_backends := {{"name": "frontend", "port": 8080}, {"name": "register", "port": 8090}}

deny contains msg if {
	input.kind == "HTTPRoute"
	ref := input.spec.rules[_].backendRefs[_]
	not {"name": ref.name, "port": ref.port} in allowed_backends
	msg := sprintf("HTTPRoute '%s' sends to %s:%v — a rule sends to frontend:8080 or register:8090", [input.metadata.name, ref.name, ref.port])
}

# On the public route the frontend receives browser navigation only. A /w/
# match without the Accept rule would send the SPA's API calls to nginx, whose
# connection to register Cilium drops (ADR-INFRA-007 §2).
html_accept := {"type": "RegularExpression", "name": "Accept", "value": "(?i).*text/html.*"}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-public"
	rule := input.spec.rules[_]
	rule.backendRefs[_].name == "frontend"
	match := rule.matches[_]
	not html_accept in object.get(match, "headers", [])
	msg := sprintf("HTTPRoute register-public sends %v to the frontend without the Accept match %v", [match.path, html_accept])
}

# The static route serves only the SPA's own files, only on GET, only from the
# frontend. A wider match would serve another path with no token required.
static_matches := {
	{"type": "Exact", "value": "/"},
	{"type": "PathPrefix", "value": "/assets/"},
	{"type": "Exact", "value": "/config.json"},
}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-static"
	match := input.spec.rules[_].matches[_]
	not match.path in static_matches
	msg := sprintf("HTTPRoute register-static matches %v, which is not one of the SPA paths %v", [match.path, static_matches])
}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-static"
	match := input.spec.rules[_].matches[_]
	object.get(match, "method", "") != "GET"
	msg := sprintf("HTTPRoute register-static matches %v without method GET", [match.path])
}

deny contains msg if {
	input.kind == "HTTPRoute"
	input.metadata.name == "register-static"
	ref := input.spec.rules[_].backendRefs[_]
	ref.name != "frontend"
	msg := sprintf("HTTPRoute register-static sends to %s — it sends only to the frontend", [ref.name])
}

# Every route attaches to the one front door.
deny contains msg if {
	input.kind == "HTTPRoute"
	not attaches_to_front_door
	msg := sprintf("HTTPRoute '%s' does not attach to the Gateway register-ingress", [input.metadata.name])
}

attaches_to_front_door if {
	input.spec.parentRefs[_].name == "register-ingress"
}

# A route filter that sets an identity header would write a value no token
# vouches for.
identity_headers := {"x-user-id", "x-user-email", "x-user-roles"}

deny contains msg if {
	input.kind == "HTTPRoute"
	filter := input.spec.rules[_].filters[_]
	filter.type == "RequestHeaderModifier"
	op := ["set", "add"][_]
	header := filter.requestHeaderModifier[op][_]
	lower(header.name) in identity_headers
	msg := sprintf("HTTPRoute '%s' %ss identity header '%s' — only the token filter may write it", [input.metadata.name, op, header.name])
}
