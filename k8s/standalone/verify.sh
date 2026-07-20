#!/usr/bin/env bash
# verify.sh — smoke test a k8s-standalone install. Returns 0 on success.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

fail=0
NS="${NAMESPACE:-agent-platform}"

check_k8s_pods_ready() {
  local label="$1" expected="$2"
  local ready
  ready="$(kubectl -n "${NS}" get deploy -l "${label}" -o jsonpath='{.items[*].status.readyReplicas}' 2>/dev/null | tr -d ' ')"
  if [[ -z "${ready}" ]]; then
    echo "  ✗ no deployments matching ${label} in ${NS}"
    fail=1; return
  fi
  if (( ready >= expected )); then
    echo "  ✓ ${label}: ${ready}/${expected} replicas ready"
  else
    echo "  ✗ ${label}: only ${ready}/${expected} replicas ready"
    fail=1
  fi
}

echo "verify: k8s-standalone (ns=${NS})"
check_k8s_pods_ready "app.kubernetes.io/name=backend"   1
check_k8s_pods_ready "app.kubernetes.io/name=litellm"   1
check_k8s_pods_ready "app.kubernetes.io/name=frontend"  1
check_k8s_pods_ready "app.kubernetes.io/name=postgres"  1
check_k8s_pods_ready "app.kubernetes.io/name=redis"     1
check_k8s_pods_ready "app.kubernetes.io/name=prometheus" 1

if (( fail == 0 )); then
  echo ">>> verify OK (flavor=k8s-standalone)"
else
  echo ">>> verify FAILED (flavor=k8s-standalone)" >&2
fi
exit "${fail}"