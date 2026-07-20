#!/usr/bin/env bash
# uninstall.sh — tear down dc-distribution. --purge also removes volumes.
# The two compose projects (parent + litellm substack) are torn down in
# reverse order.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

ENV_FILE="${SCRIPT_DIR}/.env"
PURGE=0
for arg in "$@"; do
  case "${arg}" in
    --purge)      PURGE=1 ;;
    --env-file=*) ENV_FILE="${arg#*=}" ;;
    -h|--help)
      sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//' | tr -d '\r'
      exit 0 ;;
    *) ;;
  esac
done

echo ">>> litellm substack down (purge=${PURGE})"
docker compose \
  -f "${SCRIPT_DIR}/manifests/litellm/docker-compose.yml" \
  --env-file "${ENV_FILE}" \
  -p agent-platform-litellm \
  down ${PURGE:+-v}

echo ">>> parent stack down (purge=${PURGE})"
docker compose \
  -f "${SCRIPT_DIR}/manifests/docker-compose.yml" \
  --env-file "${ENV_FILE}" \
  -p agent-platform \
  down ${PURGE:+-v}

echo ">>> uninstalled flavor=dc-distribution (purge=${PURGE})"