#!/usr/bin/env bash
# install.sh — install the k8s-ha flavor via Helm.
#
# High-availability: backend + litellm run with multiple replicas + HPA +
# PDB + Ingress. Postgres + Redis are EXTERNAL — PG_HOST / REDIS_HOST /
# INGRESS_HOST are REQUIRED.
#
# Usage: install.sh [--skip-image-load] [--env-file=<path>] [--images=<path>]
#                   [--namespace=<name>]

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

FLAVOR="k8s-ha"
ENV_FILE="${SCRIPT_DIR}/.env"
SKIP_IMAGE_LOAD=0
IMAGES_GZ=""
NAMESPACE_OVERRIDE=""
for arg in "$@"; do
  case "${arg}" in
    --skip-image-load)  SKIP_IMAGE_LOAD=1 ;;
    --env-file=*)       ENV_FILE="${arg#*=}" ;;
    --images=*)         IMAGES_GZ="${arg#*=}" ;;
    --namespace=*)      NAMESPACE_OVERRIDE="${arg#*=}" ;;
    -h|--help)
      sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' | tr -d '\r'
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

if [[ -n "${NAMESPACE_OVERRIDE}" ]]; then
  NAMESPACE="${NAMESPACE_OVERRIDE}"
fi
: "${NAMESPACE:=agent-platform}"

# ---------- required env validation ----------
missing=()
[[ -z "${PG_HOST:-}" ]]     && missing+=("PG_HOST")
[[ -z "${REDIS_HOST:-}" ]]  && missing+=("REDIS_HOST")
[[ -z "${INGRESS_HOST:-}" ]] && missing+=("INGRESS_HOST")
if (( ${#missing[@]} > 0 )); then
  echo "ERROR: missing required env vars for k8s-ha: ${missing[*]}" >&2
  echo "       set them in .env (or via --env-file) and re-run" >&2
  exit 1
fi

# ---------- preflight (kubectl + helm) ----------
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

# ---------- render + apply ----------
HELM_CHART="${SCRIPT_DIR}/manifests/helm"
HELM_OVERLAY="${HELM_CHART}/values-ha.yaml"

helm_set_args=()
add_set() {
  local k="$1" v="$2"
  [[ -n "${v}" ]] && helm_set_args+=(--set "${k}=${v}")
}

add_set "namespace.name"            "${NAMESPACE}"
add_set "imagePullPolicy"           "${IMAGE_PULL_POLICY:-IfNotPresent}"
add_set "images.backend"            "${BACKEND_IMAGE}"
add_set "images.litellm"            "${LITELLM_IMAGE}"
add_set "images.prometheus"         "${PROMETHEUS_IMAGE}"
add_set "images.frontend"           "${CONSOLE_IMAGE}"

add_set "litellm.config.inline"     "$(cat "${SCRIPT_DIR}/config/litellm-config.yaml")"

# Postgres / Redis are external.
add_set "postgres.enabled"          "false"
add_set "postgres.external.enabled" "true"
add_set "postgres.external.host"    "${PG_HOST}"
add_set "postgres.external.port"    "${PG_PORT:-5432}"
add_set "postgres.database"         "${POSTGRES_DB:-agentplatform}"
add_set "postgres.user"             "${POSTGRES_USER:-agentplatform_user}"

add_set "redis.external.enabled"    "true"
add_set "redis.external.host"       "${REDIS_HOST}"
add_set "redis.external.port"       "${REDIS_PORT:-6379}"

# Replicas + autoscaling.
add_set "backend.replicas"          "${BACKEND_REPLICAS:-3}"
add_set "litellm.replicas"          "${LITELLM_REPLICAS:-3}"
add_set "frontend.replicas"         "${FRONTEND_REPLICAS:-2}"
add_set "hpa.enabled"               "true"
add_set "hpa.minReplicas"           "${BACKEND_REPLICAS:-3}"
add_set "hpa.maxReplicas"           "${BACKEND_MAX_REPLICAS:-10}"
add_set "hpa.targetCPUUtilizationPercentage" "${HPA_CPU_TARGET:-70}"
add_set "podDisruptionBudget.enabled"        "true"
add_set "podDisruptionBudget.minAvailable"   "${PDB_BACKEND_MIN:-2}"

# Ingress.
add_set "ingress.enabled"           "true"
add_set "ingress.className"         "${INGRESS_CLASS:-nginx}"
add_set "ingress.hosts[0].host"     "${INGRESS_HOST}"
add_set "ingress.hosts[0].paths[0].path"     "/"
add_set "ingress.hosts[0].paths[0].pathType" "Prefix"
add_set "ingress.hosts[0].paths[0].service"  "backend"

# Secrets.
add_set "secrets.litellmMasterKey"             "${LITELLM_MASTER_KEY}"
add_set "secrets.litellmSaltKey"               "${LITELLM_SALT_KEY}"
add_set "secrets.postgresPassword"             "${POSTGRES_PASSWORD}"
add_set "secrets.backendAdminBootstrapPassword" "${ADMIN_BOOTSTRAP_PASSWORD}"

BACKEND_ENV_ARGS=()
[[ -n "${SECRETS_ENCRYPTION_KEY:-}" ]] && BACKEND_ENV_ARGS+=(--set "backend.env.SECRETS_ENCRYPTION_KEY=${SECRETS_ENCRYPTION_KEY}")
[[ -n "${SECRETS_ENCRYPTION_KEYS:-}" ]] && BACKEND_ENV_ARGS+=(--set "backend.env.SECRETS_ENCRYPTION_KEYS=${SECRETS_ENCRYPTION_KEYS}")

echo ">>> rendering Helm chart + applying"
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
helm template agent-platform "${HELM_CHART}" \
  -f "${HELM_OVERLAY}" \
  "${helm_set_args[@]}" \
  "${BACKEND_ENV_ARGS[@]}" \
  | kubectl apply -n "${NAMESPACE}" -f -

echo ">>> waiting for rollouts"
kubectl rollout status deployment/backend  -n "${NAMESPACE}" --timeout=120s || true
kubectl rollout status deployment/litellm  -n "${NAMESPACE}" --timeout=120s || true
kubectl rollout status deployment/frontend -n "${NAMESPACE}" --timeout=120s || true

echo ">>> verify"
bash "${SCRIPT_DIR}/verify.sh"

cat <<EOF

────────────────────────────────────────────────────────────────
 Agent Platform installed (flavor=${FLAVOR}, namespace=${NAMESPACE}).

   ingress host:           ${INGRESS_HOST}
     backend:               https://${INGRESS_HOST}/
   litellm (in-cluster):   http://litellm.${NAMESPACE}:4000
   backend  (in-cluster):  http://backend.${NAMESPACE}:8080

 To uninstall:  ./uninstall.sh [--purge]
────────────────────────────────────────────────────────────────
EOF