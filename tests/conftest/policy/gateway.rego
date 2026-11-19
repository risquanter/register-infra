# ── Conftest policy: gateway.rego ──────────────────────────────────────────────
# Verifies the front door: the Gateway's listener, the removal of client-sent
# identity headers, and the order in which the proxy runs its checks
# (ADR-INFRA-013 §2, ADR-INFRA-018).
#
# Run: conftest test infra/k8s/gateway/ -p tests/conftest/policy/
# ──────────────────────────────────────────────────────────────────────────────
package main

import rego.v1

# HTTPS only. Tokens and capability URLs are credentials (ADR-INFRA-013 §2).
deny contains msg if {
	input.kind == "Gateway"
	listener := input.spec.listeners[_]
	listener.protocol != "HTTPS"
	msg := sprintf("Gateway '%s' listener '%s' uses %s — only HTTPS is allowed (ADR-INFRA-013 §2)", [input.metadata.name, listener.name, listener.protocol])
}

deny contains msg if {
	input.kind == "Gateway"
	listener := input.spec.listeners[_]
	listener.protocol == "HTTPS"
	not terminates_with_certificate(listener)
	msg := sprintf("Gateway '%s' listener '%s' must terminate TLS with a certificate reference", [input.metadata.name, listener.name])
}

terminates_with_certificate(listener) if {
	listener.tls.mode == "Terminate"
	count(listener.tls.certificateRefs) > 0
}

# The Gateway takes its filter order from an EnvoyProxy resource.
deny contains msg if {
	input.kind == "Gateway"
	object.get(input.spec, ["infrastructure", "parametersRef", "kind"], "") != "EnvoyProxy"
	msg := sprintf("Gateway '%s' does not reference an EnvoyProxy through infrastructure.parametersRef — the default filter order runs OPA before the token filter", [input.metadata.name])
}

# OPA runs after the authorization filter, which runs after the token filter.
# The default order runs it first, and OPA then sees no roles header.
deny contains msg if {
	input.kind == "EnvoyProxy"
	not orders_ext_authz_after_rbac
	msg := sprintf("EnvoyProxy '%s' does not place envoy.filters.http.ext_authz after envoy.filters.http.rbac", [input.metadata.name])
}

orders_ext_authz_after_rbac if {
	entry := input.spec.filterOrder[_]
	entry.name == "envoy.filters.http.ext_authz"
	entry.after == "envoy.filters.http.rbac"
}

# The default access-log format writes the request path, and a capability
# URL's path is the workspace key (ADR-INFRA-018 §1). The EnvoyProxy sets its
# own format, and no value in it names a path.
deny contains msg if {
	input.kind == "EnvoyProxy"
	count(object.get(input.spec, ["telemetry", "accessLog", "settings"], [])) == 0
	msg := sprintf("EnvoyProxy '%s' has no access-log settings — the default format logs x-envoy-origin-path, which holds the workspace key", [input.metadata.name])
}

deny contains msg if {
	input.kind == "EnvoyProxy"
	setting := input.spec.telemetry.accessLog.settings[_]
	walk(object.get(setting, "format", {}), [_, value])
	is_string(value)
	contains(upper(value), "PATH")
	msg := sprintf("EnvoyProxy '%s' access-log format names a path (%s) — a capability URL's path is the workspace key", [input.metadata.name, value])
}

# A client-sent identity header is removed before routing. A removal that
# leaves one of the three lets the client forge it (register ADR-012 §6).
identity_headers := {"x-user-id", "x-user-email", "x-user-roles"}

deny contains msg if {
	input.kind == "ClientTrafficPolicy"
	removed := {lower(h) | h := input.spec.headers.earlyRequestHeaders.remove[_]}
	missing := identity_headers - removed
	count(missing) > 0
	msg := sprintf("ClientTrafficPolicy '%s' does not remove the identity headers %v", [input.metadata.name, missing])
}
