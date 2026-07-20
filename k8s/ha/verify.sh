#!/usr/bin/env bash
# verify.sh — smoke test a k8s-ha install. Returns 0 on success.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

fail=0
NS="${NAMESPACE:-agent-platform}"
BR="${BACKEND_REPLICAS:-3}"
LR="${LITELLM_REPLICAS:-3}"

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

echo "verify: k8s-ha (ns=${NS})"
check_k8s_pods_ready "app.kubernetes.io/name=backend"   "${BR}"
check_k8s_pods_ready "app.kubernetes.io/name=litellm"   "${LR}"
check_k8s_pods_ready "app.kubernetes.io/name=frontend"  "${FRONTEND_REPLICAS:-2}"

# External services: DNS-only check (best-effort).
for hp in "postgres:${PG_HOST:-}:${PG_PORT:-5432}" "redis:${REDIS_HOST:-}:${REDIS_PORT:-6379}"; do
  name="${hp%%:*}"; hostport="${hp#*:}"
  host="${hostport%%:*}"; port="${hostport##*:}"
  if [[ -n "${host}" ]]; then
    if getent hosts "${host}" >/dev/null 2>&1; then
      echo "  ✓ ${name} DNS resolves: ${host}"
    else
      echo "  ⚠ ${name} DNS unresolved: ${host} (skipping TCP probe)"
    fi
  fi
done

if (( fail == 0 )); then
  echo ">>> verify OK (flavor=k8s-ha)"
else
  echo ">>> verify FAILED (flavor=k8s-ha)" >&2
fi
exit "${fail}"