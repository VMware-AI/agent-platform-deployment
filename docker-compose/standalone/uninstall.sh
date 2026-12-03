#!/usr/bin/env bash
# uninstall.sh — tear down a dc-standalone install.
#
# Usage:
#   uninstall.sh                  stop containers + WIPE named volumes (pg / redis / prom data).
#                                 (Previously this was `./install.sh clean`; install.sh no longer
#                                  has a `clean` sub-action — uninstall.sh owns all teardown.)
#   uninstall.sh --purge          same as above + remove compose-declared docker images +
#                                 delete generated config files on this host:
#                                     .env, .secrets_encryption_key, certs/, manifests/prometheus.yml
#                                 NOTE: the local image-bundle directory
#                                 ../agent-platform-images-*/  is preserved — it is the
#                                 operator's offline install artifact, not a runtime cache.
#                                 Removing it would require re-downloading / re-extracting the
#                                 bundle on the next install; we leave it in place on purpose.
#                                 Use plain `rm -rf` if you really want it gone.
#   uninstall.sh -y|--yes         skip the --purge confirmation prompt (for automation / CI)
#   uninstall.sh --env-file=<path>    override .env location
#
# Exit codes: 0 OK, 1 user aborted --purge prompt, 2 unsupported flag.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

ENV_FILE="${SCRIPT_DIR}/.env"
PURGE=0
ASSUME_YES=0
for arg in "$@"; do
  case "${arg}" in
    --purge)        PURGE=1 ;;
    -y|--yes)       ASSUME_YES=1 ;;
    --env-file=*)   ENV_FILE="${arg#*=}" ;;
    -h|--help)
      sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//' | tr -d '\r'
      exit 0 ;;
    *) echo "WARN: unknown arg ${arg}" ;;
  esac
done

COMPOSE_FILE="${SCRIPT_DIR}/manifests/docker-compose.yml"
PROJECT_NAME="agent-platform"

# ---------- --purge confirmation (only on a TTY; -y skips) ----------
if [[ ${PURGE} -eq 1 && ${ASSUME_YES} -eq 0 && -t 0 ]]; then
  cat >&2 <<EOF
WARNING: --purge will permanently delete:

  - all containers, named volumes, and compose-declared images
    (the images are evicted from the docker image cache; if you
     re-install you will need to `docker load` them again from
     ../agent-platform-images-*/images/images.tar.gz — that
     bundle directory is preserved by --purge, NOT removed)
  - generated files on this host:
      ${SCRIPT_DIR}/.env
      ${SCRIPT_DIR}/.secrets_encryption_key
      ${SCRIPT_DIR}/certs/
      ${SCRIPT_DIR}/manifests/prometheus.yml
      ${SCRIPT_DIR}/manifests/tls.crt
      ${SCRIPT_DIR}/manifests/tls.key
      ${SCRIPT_DIR}/manifests/otel-collector/config.yaml
      ${SCRIPT_DIR}/manifests/otel-collector/env
      ${SCRIPT_DIR}/manifests/shared-spans/    # runtime jsonl — wipe
      ${SCRIPT_DIR}/manifests/marketplace/dist/          # agent package dist — wipe
      ${SCRIPT_DIR}/manifests/marketplace/backend-data/  # logo cache — wipe

  This cannot be undone. Losing .secrets_encryption_key will strand every
  encrypted credential (rotate key BEFORE purging if you need to recover).

EOF
  read -rp "Proceed with --purge? [y/N] " answer
  [[ "${answer}" =~ ^[Yy] ]] || { echo "aborted"; exit 1; }
fi

# ---------- docker side ----------
DOCKER_FLAGS=(--volumes)
[[ ${PURGE} -eq 1 ]] && DOCKER_FLAGS+=(--rmi all)

echo ">>> docker compose down (purge=${PURGE}, flags: ${DOCKER_FLAGS[*]})"
docker compose \
  -f "${COMPOSE_FILE}" \
  --env-file "${ENV_FILE}" \
  -p "${PROJECT_NAME}" \
  down "${DOCKER_FLAGS[@]}"

# ---------- host-side filesystem: only on --purge ----------
if [[ ${PURGE} -eq 1 ]]; then
  echo ">>> removing generated config files"
  rm -f  "${SCRIPT_DIR}/.env"
  rm -f  "${SCRIPT_DIR}/.secrets_encryption_key"
  rm -rf "${SCRIPT_DIR}/certs"

  # Rendered artifacts under manifests/ (compose-relative, written by install.sh).
  rm -f  "${SCRIPT_DIR}/manifests/prometheus.yml"
  # Staged TLS certs — install.sh copies SSL_CERT_PATH / SSL_KEY_PATH into
  # manifests/ so docker-compose (which resolves relative paths from its own
  # dir) can bind-mount them. Remove any that were staged this way.
  rm -f  "${SCRIPT_DIR}/manifests/tls.crt" "${SCRIPT_DIR}/manifests/tls.key"
  # OTel collector — install.sh renders config.yaml from config.template.yaml
  # and creates env from env.example on first run.
  rm -f  "${SCRIPT_DIR}/manifests/otel-collector/config.yaml"
  rm -f  "${SCRIPT_DIR}/manifests/otel-collector/env"
  # Runtime jsonl — bind-mounted host dir; wipe so the next install starts clean.
  rm -rf "${SCRIPT_DIR}/manifests/shared-spans"
  # Marketplace runtime state — the agent-package dist/ (re-populated from the
  # dist bundle / seed on the next install) and the backend's logo cache.
  # NOTE: manifests/marketplace/{config.yaml,seed/,skills/.gitkeep} are
  # release-package content — they stay.
  rm -rf "${SCRIPT_DIR}/manifests/marketplace/dist"
  rm -rf "${SCRIPT_DIR}/manifests/marketplace/backend-data"

  # Intentionally do NOT remove "${SCRIPT_DIR}/../agent-platform-images-*/":
  # that's the offline image-bundle dir the operator extracted alongside the
  # flavor tarball — it's an install artifact, not generated state. Kept on
  # disk so the next `./install.sh up` can reuse it without re-downloading.
fi

echo ">>> uninstalled flavor=dc-standalone (purge=${PURGE})"