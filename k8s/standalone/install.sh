#!/usr/bin/env bash
# install.sh — install the k8s-standalone flavor via Helm.
#
# Self-contained: postgres + redis run as StatefulSets in-cluster.
# Single-replica everything. No HPA / PDB / Ingress.
#
# Helm-based install path:
#   helm template <chart> --values .env | kubectl apply -f -
#
# Using helm template + kubectl apply (rather than helm install) gives a
# deterministic manifest dump, plays nicely with `kubectl diff`, and
# doesn't track release state — matches the existing apply-style
# semantics in the k8s-raw install path that this flavor replaces.
#
# Usage: install.sh [--skip-image-load] [--env-file=<path>] [--images=<path>]
#                   [--namespace=<name>]

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

FLAVOR="k8s-standalone"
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
      sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//' | tr -d '\r'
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
# Build a helm-friendly values.yaml from .env. Two layers:
#   1) defaults from manifests/helm/values.yaml
#   2) overlay from manifests/helm/values-standalone.yaml
# We pass --set values directly from .env so the operator doesn't have to
# write a values.yaml by hand.
HELM_CHART="${SCRIPT_DIR}/manifests/helm"
HELM_OVERLAY="${HELM_CHART}/values-standalone.yaml"

# Assemble --set flags from the env vars that the chart consumes. Bare
# `--set key=value` syntax works for both scalar and map keys in helm 3.
helm_set_args=()
add_set() {
  local k="$1" v="$2"
  [[ -n "${v}" ]] && helm_set_args+=(--set "${k}=${v}")
}

add_set "namespace.name"            "${NAMESPACE}"
add_set "imagePullPolicy"           "${IMAGE_PULL_POLICY:-IfNotPresent}"
add_set "images.backend"            "${BACKEND_IMAGE}"
add_set "images.litellm"            "${LITELLM_IMAGE}"
add_set "images.postgres"           "${POSTGRES_IMAGE}"
add_set "images.redis"              "${REDIS_IMAGE}"
add_set "images.prometheus"         "${PROMETHEUS_IMAGE}"
add_set "images.frontend"           "${CONSOLE_IMAGE}"

# Litellm config — bundle the file from config/litellm-config.yaml.
add_set "litellm.config.inline"     "$(cat "${SCRIPT_DIR}/config/litellm-config.yaml")"

# Postgres (in-cluster StatefulSet)
add_set "postgres.enabled"          "true"
add_set "postgres.external.enabled" "false"
add_set "postgres.database"         "${POSTGRES_DB:-agentplatform}"
add_set "postgres.user"             "${POSTGRES_USER:-agentplatform_user}"
add_set "postgres.statefulset.storageSize"    "${POSTGRES_STORAGE:-8Gi}"
add_set "postgres.statefulset.storageClassName" "${POSTGRES_STORAGE_CLASS:-}"

# Redis (in-cluster StatefulSet)
add_set "redis.statefulset.storageSize"       "${REDIS_STORAGE:-4Gi}"
add_set "redis.statefulset.storageClassName"  "${REDIS_STORAGE_CLASS:-}"

# Frontend service
add_set "frontend.service.type"     "${FRONTEND_SERVICE_TYPE:-NodePort}"
add_set "frontend.service.nodePort" "${FRONTEND_NODEPORT:-30080}"

# Secrets
add_set "secrets.litellmMasterKey"             "${LITELLM_MASTER_KEY}"
add_set "secrets.litellmSaltKey"               "${LITELLM_SALT_KEY}"
add_set "secrets.postgresPassword"             "${POSTGRES_PASSWORD}"
add_set "secrets.backendAdminBootstrapPassword" "${ADMIN_BOOTSTRAP_PASSWORD}"

# Backend container env (passed through as env vars so they reach the pod).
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

# ---------- wait for rollouts ----------
echo ">>> waiting for rollouts"
kubectl rollout status deployment/backend  -n "${NAMESPACE}" --timeout=120s || true
kubectl rollout status deployment/litellm  -n "${NAMESPACE}" --timeout=120s || true
kubectl rollout status deployment/frontend -n "${NAMESPACE}" --timeout=120s || true

# ---------- verify ----------
echo ">>> verify"
bash "${SCRIPT_DIR}/verify.sh"

# ---------- banner ----------
cat <<EOF

────────────────────────────────────────────────────────────────
 Agent Platform installed (flavor=${FLAVOR}, namespace=${NAMESPACE}).

   frontend NodePort:    http://<node-ip>:${FRONTEND_NODEPORT:-30080}
   litellm (in-cluster): http://litellm.${NAMESPACE}:4000
   backend  (in-cluster): http://backend.${NAMESPACE}:8080
   prometheus:           http://prometheus.${NAMESPACE}:9090

 To uninstall:  ./uninstall.sh [--purge]
────────────────────────────────────────────────────────────────
EOF