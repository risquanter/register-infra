# ── Conftest policy: combined/watchlist.rego ───────────────────────────────────
# Checks that every namespace in Envoy Gateway's watch list has an entry in the
# namespaces chart. The platform module creates each watched namespace without
# labels, and the chart's entry is what gives it its Pod Security labels and
# LimitRange.
#
# Run: conftest test --combine --namespace watchlist \
#        -p tests/conftest/policy/combined \
#        infra/terraform/modules/platform/main.tf infra/helm/namespaces/values.yaml
# ──────────────────────────────────────────────────────────────────────────────
package watchlist

import rego.v1

docs := [d.contents | d := input[_]]

watched := {ns |
	block := docs[_].locals[_]
	ns := block.watched_namespaces[_]
}

charted := {entry.name | entry := docs[_].namespaces[_]}

deny contains msg if {
	not watch_list_defined
	msg := "no locals block defines watched_namespaces — the check has no watch list to compare"
}

watch_list_defined if {
	block := docs[_].locals[_]
	block.watched_namespaces
}

deny contains msg if {
	count(charted) == 0
	msg := "no namespaces entries found — the check has no chart entries to compare"
}

deny contains msg if {
	ns := watched[_]
	not charted[ns]
	msg := sprintf("namespace '%s' is in Envoy Gateway's watch list and has no entry in infra/helm/namespaces/values.yaml, so nothing gives it Pod Security labels", [ns])
}
