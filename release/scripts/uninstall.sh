#!/usr/bin/env bash
# uninstall.sh — tear down a previously installed agent platform flavor.
#
# Usage:
#   uninstall.sh [--flavor=<flavor>] [--purge] [--env-file=<path>]
#
# --purge  also deletes StatefulSet PVCs (k8s) or named volumes (compose).
#
# Exits: 0 on success, 2 on bad flavor, 3 on apply/delete failure.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

FLAVOR=""
ENV_FILE=""
PURGE=0
for arg in "$@"; do
  case "${arg}" in
    --flavor=*)   FLAVOR="${arg#*=}" ;;
    --env-file=*) ENV_FILE="${arg#*=}" ;;
    --purge)      PURGE=1 ;;
    -h|--help)
      sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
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

if [[ -n "${ENV_FILE}" && -f "${ENV_FILE}" ]]; then
  set -a; . "${ENV_FILE}"; set +a
fi

NS="${NAMESPACE:-agent-platform}"

case "${FLAVOR}" in
  dc-standalone)
    set -a; [[ -f "${ENV_FILE}" ]] && . "${ENV_FILE}"; set +a
    docker compose down ${PURGE:+-v} \
      --env-file "${ENV_FILE:-/dev/null}" \
      -f ./docker-compose.yml
    ;;

  dc-distribution)
    set -a; [[ -f "${ENV_FILE}" ]] && . "${ENV_FILE}"; set +a
    docker compose down ${PURGE:+-v} -f ./litellm/docker-compose.yml \
      --env-file ./litellm/.env
    docker compose down ${PURGE:+-v} -f ./docker-compose.yml \
      --env-file "${ENV_FILE:-/dev/null}"
    ;;

  k8s-standalone|k8s-ha)
    kubectl delete -f . -n "${NS}" --ignore-not-found
    if [[ ${PURGE} -eq 1 ]]; then
      kubectl delete pvc -n "${NS}" \
        -l app.kubernetes.io/part-of=agent-platform \
        --ignore-not-found || true
    fi
    if [[ ${PURGE} -eq 1 ]]; then
      kubectl delete namespace "${NS}" --ignore-not-found || true
    fi
    ;;
esac

echo ">>> uninstalled flavor=${FLAVOR} (purge=${PURGE})"