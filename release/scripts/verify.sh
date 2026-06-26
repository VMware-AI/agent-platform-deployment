#!/usr/bin/env bash
# verify.sh — smoke test an installed agent platform flavor.
#
# Usage:
#   verify.sh [--flavor=<flavor>] [--timeout=<seconds>]
#
# Returns 0 if all checks pass, 1 if any check fails.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

FLAVOR=""
TIMEOUT=60
for arg in "$@"; do
  case "${arg}" in
    --flavor=*)  FLAVOR="${arg#*=}"  ;;
    --timeout=*) TIMEOUT="${arg#*=}" ;;
    *) ;;
  esac
done

if [[ -z "${FLAVOR}" ]]; then
  FLAVOR="$(awk '/^default_flavor:[[:space:]]*/ { sub(/^default_flavor:[[:space:]]*/, ""); print; exit }' "${RELEASE_ROOT}/manifest.yaml")"
fi
case "${FLAVOR}" in
  dc-standalone|dc-distribution|k8s-standalone|k8s-ha) ;;
  *) echo "ERROR: unknown flavor ${FLAVOR}" >&2; exit 2 ;;
esac

fail=0
note() { echo "    $*" >&2; }

check_tcp() {
  local host="$1" port="$2" label="$3"
  if bash -c "</dev/tcp/${host}/${port}" 2>/dev/null; then
    echo "  ✓ ${label} (${host}:${port})"
  else
    echo "  ✗ ${label} (${host}:${port})"
    fail=1
  fi
}

check_http() {
  local url="$1" label="$2"
  if curl -fsS --max-time 5 "${url}" >/dev/null 2>&1; then
    echo "  ✓ ${label} (${url})"
  else
    echo "  ✗ ${label} (${url})"
    fail=1
  fi
}

check_container_up() {
  local name="$1"
  if docker inspect -f '{{.State.Running}}' "${name}" 2>/dev/null | grep -q true; then
    echo "  ✓ container ${name} running"
  else
    echo "  ✗ container ${name} not running"
    fail=1
  fi
}

check_k8s_pods_ready() {
  local ns="$1" label="$2" expected="$3"
  local ready
  ready="$(kubectl -n "${ns}" get deploy -l "${label}" -o jsonpath='{.items[*].status.readyReplicas}' 2>/dev/null | tr -d ' ')"
  if [[ -z "${ready}" ]]; then
    echo "  ✗ no deployments matching ${label} in ${ns}"
    fail=1; return
  fi
  if (( ready >= expected )); then
    echo "  ✓ ${label}: ${ready}/${expected} replicas ready"
  else
    echo "  ✗ ${label}: only ${ready}/${expected} replicas ready"
    fail=1
  fi
}

case "${FLAVOR}" in
  dc-standalone)
    echo "verify: dc-standalone"
    for c in litellm postgres redis litellm-prometheus; do check_container_up "$c"; done
    check_http "http://localhost:4000/health/liveliness" "litellm liveliness"
    check_http "http://localhost:9090/-/ready"            "prometheus ready"
    ;;

  dc-distribution)
    echo "verify: dc-distribution"
    for c in agent-postgres agent-redis; do check_container_up "$c"; done
    for c in litellm litellm-postgres litellm-redis litellm-prometheus; do check_container_up "$c"; done
    check_http "http://localhost:4000/health/liveliness" "litellm liveliness"
    ;;

  k8s-standalone)
    NS="${NAMESPACE:-agent-platform}"
    echo "verify: k8s-standalone (ns=${NS})"
    check_k8s_pods_ready "${NS}" "app.kubernetes.io/name=backend"   1
    check_k8s_pods_ready "${NS}" "app.kubernetes.io/name=litellm"   1
    check_k8s_pods_ready "${NS}" "app.kubernetes.io/name=frontend"  1
    check_k8s_pods_ready "${NS}" "app.kubernetes.io/name=postgres"  1
    check_k8s_pods_ready "${NS}" "app.kubernetes.io/name=redis"     1
    check_k8s_pods_ready "${NS}" "app.kubernetes.io/name=prometheus" 1
    ;;

  k8s-ha)
    NS="${NAMESPACE:-agent-platform}"
    BR="${BACKEND_REPLICAS:-3}"
    LR="${LITELLM_REPLICAS:-3}"
    echo "verify: k8s-ha (ns=${NS})"
    check_k8s_pods_ready "${NS}" "app.kubernetes.io/name=backend"   "${BR}"
    check_k8s_pods_ready "${NS}" "app.kubernetes.io/name=litellm"   "${LR}"
    check_k8s_pods_ready "${NS}" "app.kubernetes.io/name=frontend"  2
    # External services: just verify DNS resolves (best-effort)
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
    ;;
esac

if (( fail == 0 )); then
  echo ">>> verify OK (flavor=${FLAVOR})"
else
  echo ">>> verify FAILED (flavor=${FLAVOR})" >&2
fi
exit "${fail}"