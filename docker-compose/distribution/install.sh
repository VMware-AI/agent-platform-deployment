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

# ---------- auto-fill critical secrets ----------
# The operator-facing .env.example deliberately omits *_KEY / *_PASSWORD vars
# to keep the file minimal (they are listed there as commented-out
# references). install.sh fills them in if absent / empty, with strong random
# values. Operator-supplied non-empty values are preserved.
set_env_var() {
  local key="$1" value="$2" file="$3"
  if grep -q "^${key}=" "${file}" 2>/dev/null; then
    awk -v k="${key}" -v v="${value}" '
      BEGIN { found=0 }
      $0 ~ "^" k "=" { print k "=" v; found=1; next }
      { print }
      END { if (!found) print k "=" v }
    ' "${file}" > "${file}.tmp" && mv "${file}.tmp" "${file}"
  else
    printf '\n%s=%s\n' "${key}" "${value}" >> "${file}"
  fi
}
ensure_secret() {
  local key="$1"
  local current="${!key:-}"
  [[ -n "$current" ]] && return 0
  local val
  case "$key" in
    # The litellm master key is also the bearer token prometheus scrapes
    # /metrics with — so it must be a valid `sk-…` value.
    LITELLM_MASTER_KEY) val="sk-local-$(openssl rand -base64 24 | tr -d '/+=' | head -c 24)" ;;
    # Cryptographic keys don't have a complexity policy (they're not user passwords).
    LITELLM_SALT_KEY)  val="$(openssl rand -hex 24)" ;;
    POSTGRES_PASSWORD) val="$(openssl rand -hex 24)" ;;
    *)                 val="$(openssl rand -hex 32)" ;;
  esac
  set_env_var "$key" "$val" "${ENV_FILE}"
  printf -v "$key" '%s' "$val"
  echo ">>> ${key}: auto-generated"
}
ensure_secret LITELLM_MASTER_KEY
ensure_secret LITELLM_SALT_KEY
ensure_secret POSTGRES_PASSWORD

# ---------- backwards compat: strip legacy registry prefix from image vars ----------
# Earlier versions of .env.example had full image refs like
# LITELLM_IMAGE=quay.io/vmware-ai/litellm:v1.89.4. The new format splits
# this into IMAGE_REGISTRY + repo:tag (see compose: ${IMAGE_REGISTRY}/${LITELLM_IMAGE}).
# If an existing .env still has the old full format, strip the prefix so
# compose doesn't build "quay.io/vmware-ai/quay.io/vmware-ai/...", and
# persist the normalized form back to .env so subsequent manual `docker
# compose` invocations work without re-running install.sh.
normalize_legacy_image_vars() {
  local prefix="${IMAGE_REGISTRY:-quay.io/vmware-ai}/"
  local changed=0
  for var in LITELLM_IMAGE BACKEND_IMAGE CONSOLE_IMAGE POSTGRES_IMAGE REDIS_IMAGE PROMETHEUS_IMAGE; do
    local val="${!var:-}"
    [[ -z "${val}" ]] && continue
    if [[ "${val}" == "${prefix}"* ]]; then
      local stripped="${val#"${prefix}"}"
      printf -v "${var}" '%s' "${stripped}"
      echo ">>> ${var}: stripped legacy '${prefix}' prefix (now: ${stripped})"
      set_env_var "${var}" "${stripped}" "${ENV_FILE}"
      changed=1
    fi
  done
  return 0
}
normalize_legacy_image_vars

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

# ---------- render prometheus.yml from template ----------
# Render ${SCRIPT_DIR}/config/prometheus.yml.tmpl → ${SCRIPT_DIR}/config/prometheus.yml
# (the compose file bind-mounts ../../config/prometheus.yml, i.e. the flavor
# root's config/ dir). Substitute <LITELLM_API_KEY> with the same
# LITELLM_MASTER_KEY that gets injected into the litellm container, so
# prometheus's bearer token matches litellm's expectation and the
# litellm-proxy target reports UP — without it litellm answers /metrics with
# 401 and prometheus marks the target DOWN.
PROM_TEMPLATE="${SCRIPT_DIR}/config/prometheus.yml.tmpl"
PROM_OUT="${SCRIPT_DIR}/config/prometheus.yml"
if [[ -f "${PROM_TEMPLATE}" ]]; then
  if [[ -z "${LITELLM_MASTER_KEY:-}" ]]; then
    echo "ERROR: LITELLM_MASTER_KEY is empty — cannot render prometheus.yml." >&2
    echo "       (generate-secrets.sh should have generated one above; if not, set it in .env)" >&2
    exit 1
  fi
  # Render to a temp file, then write IN PLACE (truncate + rewrite, keeping
  # the inode). The prometheus container bind-mounts this exact file; replacing
  # it (a new inode) would leave the container bound to the old file.
  prom_tmp="$(mktemp "${SCRIPT_DIR}/config/.prometheus.yml.XXXXXX")"
  chmod 644 "${prom_tmp}"
  sed "s|<LITELLM_API_KEY>|${LITELLM_MASTER_KEY}|g" "${PROM_TEMPLATE}" > "${prom_tmp}"
  cat "${prom_tmp}" > "${PROM_OUT}"
  rm -f "${prom_tmp}"
  echo ">>> rendered config/prometheus.yml.tmpl → config/prometheus.yml (LITELLM_API_KEY substituted)"
else
  echo "ERROR: ${PROM_TEMPLATE} not found" >&2
  echo "       (Makefile should package prometheus.yml.tmpl alongside the tarball)" >&2
  exit 1
fi
# Must be world-readable: the prometheus container runs as UID 65534 (nobody)
# and bind-mounts preserve the host file's mode — mode 600 owned by root
# would EACCES.
chmod 644 "${PROM_OUT}"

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