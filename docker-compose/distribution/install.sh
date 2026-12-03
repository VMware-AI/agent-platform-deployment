#!/usr/bin/env bash
# install.sh — install the dc-distribution flavor.
#
# Two compose projects run side-by-side:
#   - Parent stack (manifests/docker-compose.yml): agent-postgres +
#     agent-redis for the Go control plane.
#   - Litellm substack (manifests/litellm/docker-compose.yml): litellm +
#     litellm-postgres + litellm-redis + litellm-prometheus.
#
# The Go backend itself runs OUTSIDE compose (in the backend repo via
# `make run`), pointed at the parent + litellm stacks.
#
# Usage: install.sh [--skip-image-load] [--env-file=<path>] [--images=<path>]

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

FLAVOR="dc-distribution"
ENV_FILE="${SCRIPT_DIR}/.env"
SKIP_IMAGE_LOAD=0
IMAGES_GZ=""
for arg in "$@"; do
  case "${arg}" in
    --skip-image-load)  SKIP_IMAGE_LOAD=1 ;;
    --env-file=*)       ENV_FILE="${arg#*=}" ;;
    --images=*)         IMAGES_GZ="${arg#*=}" ;;
    -h|--help)
      sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//' | tr -d '\r'
      exit 0 ;;
    *) echo "WARN: unknown arg ${arg}" ;;
  esac
done

# ---------- env file ----------
if [[ ! -f "${ENV_FILE}" ]]; then
  if [[ -f "${SCRIPT_DIR}/.env.example" ]]; then
    ENV_FILE="${SCRIPT_DIR}/.env"
    echo ">>> no .env found; generating one from .env.example"
    bash "${SCRIPT_DIR}/scripts/generate-secrets.sh" "${ENV_FILE}" "${SCRIPT_DIR}/.env.example"
  else
    echo "ERROR: --env-file=... is required" >&2
    exit 1
  fi
fi
set -a; . "${ENV_FILE}"; set +a
echo ">>> flavor=${FLAVOR}, env=${ENV_FILE}"

# ---------- preflight ----------
echo ">>> preflight"
bash "${SCRIPT_DIR}/scripts/preflight.sh" --flavor="${FLAVOR}"

# ---------- locate images ----------
# The offline image bundle is a SIBLING of the flavor dir: the tarball
# creates `agent-platform-images-<v>-<arch>/` (see Makefile
# RELEASE_DIR_IMAGES_PREFIX) and the operator extracts it next to the
# flavor dir. The bare `images/` name stays as a fallback for bundles
# extracted by hand under that name.
# The shared bundle locator: in the released tarball it ships next to this
# script (scripts/); in a source checkout it lives at the repo root
# (common/scripts/). `source` of a missing file aborts the shell even
# when it is the left side of `||`, so probe the path with a test first.
__lb_helper=""
for __lb_c in "${SCRIPT_DIR}/scripts/locate-bundle.sh" \
               "${SCRIPT_DIR}/../../common/scripts/locate-bundle.sh"; do
  if [[ -f "${__lb_c}" ]]; then __lb_helper="${__lb_c}"; break; fi
done
if [[ -z "${__lb_helper}" ]]; then
  echo "ERROR: locate-bundle.sh not found" >&2
  exit 1
fi
# shellcheck source=/dev/null
. "${__lb_helper}"
unset __lb_c __lb_helper

if [[ -z "${IMAGES_GZ}" ]]; then
  IMAGES_GZ="$(locate_bundle "${SCRIPT_DIR}" agent-platform-images \
                 "images/images.tar.gz" || true)"
fi
if [[ -z "${IMAGES_GZ}" ]]; then
  IMAGES_GZ="$(cd "${SCRIPT_DIR}/.." && pwd)/images/images.tar.gz"
fi
if [[ ${SKIP_IMAGE_LOAD} -eq 0 ]]; then
  if [[ ! -f "${IMAGES_GZ}" ]]; then
    echo "ERROR: images bundle not found at ${IMAGES_GZ}" >&2
    echo "       this release ships no image bundle — build one with 'make package-images'" >&2
    echo "       (the image list is origin-images-list.txt) and extract it as a sibling" >&2
    echo "       of this directory, OR pass --images=<path>" >&2
    exit 1
  fi
  echo ">>> loading images from ${IMAGES_GZ}"
  bash "${SCRIPT_DIR}/scripts/load-images.sh" "${IMAGES_GZ}"
fi

# ---------- apply (parent + litellm substack) ----------
echo ">>> starting parent stack (postgres + redis for backend)"
docker compose \
  -f "${SCRIPT_DIR}/manifests/docker-compose.yml" \
  --env-file "${ENV_FILE}" \
  -p agent-platform \
  up -d

echo ">>> starting litellm substack (litellm + litellm-pg + litellm-redis + prometheus)"
docker compose \
  -f "${SCRIPT_DIR}/manifests/litellm/docker-compose.yml" \
  --env-file "${ENV_FILE}" \
  -p agent-platform-litellm \
  up -d

# ---------- verify ----------
echo ">>> verify"
bash "${SCRIPT_DIR}/verify.sh"

# ---------- banner ----------
BACKEND_PORT_VAL="${BACKEND_PORT:-8080}"
CONSOLE_PORT_VAL="${CONSOLE_PORT:-80}"
cat <<EOF

────────────────────────────────────────────────────────────────
 Agent Platform installed (flavor=${FLAVOR}).

   Parent stack (postgres + redis):   docker compose -p agent-platform ps
   Litellm substack:                  docker compose -p agent-platform-litellm ps
   litellm admin UI:                  http://localhost:4000/ui
   litellm proxy:                     http://localhost:4000
   prometheus:                        http://localhost:9090

 Point the backend at it (run in agent-platform-backend/):
   LITELLM_MASTER_KEY=\$(grep ^LITELLM_MASTER_KEY= .env | cut -d= -f2-) \\
   ALLOWED_ORIGINS=http://localhost:5173 \\
   ADMIN_BOOTSTRAP_PASSWORD=<from .env> \\
   BACKEND_PORT=${BACKEND_PORT_VAL}  CONSOLE_PORT=${CONSOLE_PORT_VAL} \\
   make run

 To uninstall:  ./uninstall.sh [--purge]
────────────────────────────────────────────────────────────────
EOF