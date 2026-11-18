#!/usr/bin/env bash
# Runs the named BATS suites against the local k3d cluster.
#
#   tests/bats/run-suites.sh encryption               tests/bats/encryption.bats only
#   tests/bats/run-suites.sh encryption edge-routing  those two, in that order
#   tests/bats/run-suites.sh all                      every suite in tests/bats/
#
# A suite is named by its file name without .bats. KUBECONFIG defaults to the
# kubeconfig the local Terraform apply writes. Before any suite starts, the
# script checks that the API server answers and that no node carries the
# disk-pressure taint, because either one fails every suite for a reason that
# is not the suite's. It stops at the first failing suite.
set -euo pipefail

cd "$(dirname "$0")/../.."

export KUBECONFIG="${KUBECONFIG:-infra/terraform/envs/local/kubeconfig.yaml}"

suites=()
for arg in "$@"; do
  case "$arg" in
    all) suites+=(tests/bats/*.bats) ;;
    *)
      if [ ! -f "tests/bats/$arg.bats" ]; then
        echo "unknown suite: $arg (a file name in tests/bats/ without .bats, or all)" >&2
        exit 2
      fi
      suites+=("tests/bats/$arg.bats") ;;
  esac
done
if [ "${#suites[@]}" -eq 0 ]; then
  echo "name at least one suite, or all" >&2
  exit 2
fi

echo "==> checking the cluster at $KUBECONFIG"
if ! kubectl version --request-timeout=5s >/dev/null; then
  echo "the API server does not answer; is the cluster up?" >&2
  exit 2
fi
pressured="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.taints[*].key}{"\n"}{end}' | grep node.kubernetes.io/disk-pressure || true)"
if [ -n "$pressured" ]; then
  echo "a node carries node.kubernetes.io/disk-pressure: $pressured" >&2
  echo "free disk space first: docs/DISK-SPACE.md" >&2
  exit 2
fi

for suite in "${suites[@]}"; do
  echo "==> running $suite"
  bats "$suite"
done
