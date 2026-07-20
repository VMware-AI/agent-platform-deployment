#!/usr/bin/env bash
# uninstall.sh — tear down k8s-standalone. --purge also removes the
# StatefulSet PVCs and the namespace.
#
# Usage: uninstall.sh [--purge] [--env-file=<path>] [--namespace=<name>]

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

ENV_FILE="${SCRIPT_DIR}/.env"
PURGE=0
NAMESPACE_OVERRIDE=""
for arg in "$@"; do
  case "${arg}" in
    --purge)      PURGE=1 ;;
    --env-file=*) ENV_FILE="${arg#*=}" ;;
    --namespace=*) NAMESPACE_OVERRIDE="${arg#*=}" ;;
    -h|--help)
      sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//' | tr -d '\r'
      exit 0 ;;
    *) ;;
  esac
done

if [[ -n "${ENV_FILE}" && -f "${ENV_FILE}" ]]; then
  set -a; . "${ENV_FILE}"; set +a
fi
if [[ -n "${NAMESPACE_OVERRIDE}" ]]; then
  NAMESPACE="${NAMESPACE_OVERRIDE}"
fi
: "${NAMESPACE:=agent-platform}"

echo ">>> helm uninstall + namespace cleanup (ns=${NAMESPACE}, purge=${PURGE})"
helm uninstall agent-platform -n "${NAMESPACE}" --ignore-not-found || true

if [[ ${PURGE} -eq 1 ]]; then
  echo ">>> deleting PVCs"
  kubectl delete pvc -n "${NAMESPACE}" \
    -l app.kubernetes.io/part-of=agent-platform \
    --ignore-not-found || true
  echo ">>> deleting namespace"
  kubectl delete namespace "${NAMESPACE}" --ignore-not-found || true
fi

echo ">>> uninstalled flavor=k8s-standalone (purge=${PURGE})"