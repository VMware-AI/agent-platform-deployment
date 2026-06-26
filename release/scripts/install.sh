#!/usr/bin/env bash
# install.sh — install the agent platform from a release tarball on the target
# machine. The tarball layout:
#
#   agent-platform-<ver>.tar.gz
#   ├── manifest.yaml
#   ├── images/images.tar.gz                 (offline image bundle; `docker load -i`)
#   ├── manifests/<flavor>.tar               (rendered/templated manifests)
#   ├── common/                              (env template, litellm config, scripts)
#   └── scripts/{install,uninstall,verify}.sh
#
# Usage:
#   install.sh [--flavor=<flavor>] [--env-file=<path>] [--skip-image-load]
#
# Flavor selection priority:
#   1. --flavor
#   2. FLAVOR env var
#   3. manifest.yaml `default_flavor`
#   4. fail
#
# Valid flavors: dc-standalone, dc-distribution, k8s-standalone, k8s-ha
#
# Exit codes: 0 OK, 1 preflight failed, 2 unsupported flavor, 3 kubectl/compose failed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

FLAVOR=""
ENV_FILE=""
SKIP_IMAGE_LOAD=0
ARCH="linux/amd64"
for arg in "$@"; do
  case "${arg}" in
    --flavor=*)         FLAVOR="${arg#*=}"      ;;
    --env-file=*)       ENV_FILE="${arg#*=}"    ;;
    --skip-image-load)  SKIP_IMAGE_LOAD=1       ;;
    --arch=*)           ARCH="${arg#*=}"        ;;
    -h|--help)
      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "WARN: unknown arg ${arg}" ;;
  esac
done

# ---------- flavor resolution ----------
MANIFEST="${RELEASE_ROOT}/manifest.yaml"
[[ -f "${MANIFEST}" ]] || { echo "ERROR: manifest.yaml not found at ${MANIFEST}" >&2; exit 2; }

if [[ -z "${FLAVOR}" ]]; then
  # Tiny parser — pulls the first scalar after "default_flavor:" from
  # release/manifest.yaml. No yq required.
  FLAVOR="$(awk '/^default_flavor:[[:space:]]*/ { sub(/^default_flavor:[[:space:]]*/, ""); print; exit }' "${MANIFEST}")"
fi
[[ -n "${FLAVOR}" ]] || { echo "ERROR: no flavor (use --flavor, FLAVOR, or set default_flavor in manifest.yaml)" >&2; exit 2; }

case "${FLAVOR}" in
  dc-standalone|dc-distribution|k8s-standalone|k8s-ha) ;;
  *) echo "ERROR: unknown flavor ${FLAVOR}" >&2; exit 2 ;;
esac

# ---------- env file ----------
if [[ -z "${ENV_FILE}" ]]; then
  for candidate in "${RELEASE_ROOT}/.env" "./.env" "${HOME}/.agent-platform.env"; do
    [[ -f "${candidate}" ]] && ENV_FILE="${candidate}" && break
  done
fi

# If still missing, generate one from the template.
if [[ -z "${ENV_FILE}" || ! -f "${ENV_FILE}" ]]; then
  GEN=""
  for candidate in \
    "${RELEASE_ROOT}/common/scripts/generate-secrets.sh" \
    "${RELEASE_ROOT}/../common/scripts/generate-secrets.sh"; do
    [[ -x "${candidate}" ]] && GEN="${candidate}" && break
  done
  if [[ -z "${GEN}" ]]; then
    echo "ERROR: --env-file is required for ${FLAVOR} (no generate-secrets.sh in tarball)" >&2
    exit 1
  fi
  ENV_FILE="${RELEASE_ROOT}/.env"
  echo ">>> no .env found; generating one (review + edit before re-running on prod)"
  bash "${GEN}" "${ENV_FILE}"
fi

# shellcheck disable=SC1090
set -a; . "${ENV_FILE}"; set +a
echo ">>> flavor=${FLAVOR}, env=${ENV_FILE}, arch=${ARCH}"

# ---------- preflight ----------
PREFLIGHT=""
for candidate in \
  "${RELEASE_ROOT}/common/scripts/preflight.sh" \
  "${RELEASE_ROOT}/../common/scripts/preflight.sh"; do
  [[ -x "${candidate}" ]] && PREFLIGHT="${candidate}" && break
done
[[ -n "${PREFLIGHT}" ]] || { echo "ERROR: preflight.sh not found in tarball" >&2; exit 1; }
echo ">>> preflight"
bash "${PREFLIGHT}" --flavor="${FLAVOR}" --arch="${ARCH}"

# ---------- extract manifests ----------
WORK="$(mktemp -d -t agent-platform-install.XXXXXX)"
trap 'rm -rf "${WORK}"' EXIT

MANIFEST_TAR="${RELEASE_ROOT}/manifests/${FLAVOR}.tar"
[[ -f "${MANIFEST_TAR}" ]] || { echo "ERROR: manifest tar missing: ${MANIFEST_TAR}" >&2; exit 1; }
echo ">>> extracting ${MANIFEST_TAR} -> ${WORK}"
tar -C "${WORK}" -xf "${MANIFEST_TAR}"

# ---------- image load ----------
if [[ ${SKIP_IMAGE_LOAD} -eq 0 && -f "${RELEASE_ROOT}/images/images.tar.gz" ]]; then
  echo ">>> loading images"
  LOADER=""
  for candidate in \
    "${RELEASE_ROOT}/common/scripts/load-images.sh" \
    "${RELEASE_ROOT}/../common/scripts/load-images.sh"; do
    [[ -x "${candidate}" ]] && LOADER="${candidate}" && break
  done
  if [[ -n "${LOADER}" ]]; then
    bash "${LOADER}" "${RELEASE_ROOT}/images/images.tar.gz" "${WORK}/images.tar"
  else
    docker load -i "${RELEASE_ROOT}/images/images.tar.gz"
  fi
fi

# ---------- render + apply ----------
case "${FLAVOR}" in
  dc-standalone)
    COMPOSE="${WORK}/docker-compose.yml"
    [[ -f "${COMPOSE}" ]] || { echo "ERROR: ${COMPOSE} missing" >&2; exit 1; }
    # Inject env values into the shell so ${VAR} in compose is resolved.
    set -a; . "${ENV_FILE}"; set +a
    docker compose -f "${COMPOSE}" --env-file "${ENV_FILE}" up -d
    ;;

  dc-distribution)
    # Two compose files: the parent stack (postgres+redis for backend) and
    # the litellm sub-stack.
    PARENT="${WORK}/docker-compose.yml"
    LITELLM_DIR="${WORK}/litellm"
    LITELLM_COMPOSE="${LITELLM_DIR}/docker-compose.yml"
    [[ -f "${PARENT}" ]]        || { echo "ERROR: ${PARENT} missing"        >&2; exit 1; }
    [[ -f "${LITELLM_COMPOSE}" ]]|| { echo "ERROR: ${LITELLM_COMPOSE} missing" >&2; exit 1; }
    set -a; . "${ENV_FILE}"; set +a
    docker compose -f "${PARENT}"       --env-file "${ENV_FILE}" up -d
    docker compose -f "${LITELLM_COMPOSE}" --env-file "${LITELLM_DIR}/.env" up -d \
      || docker compose -f "${LITELLM_COMPOSE}" --env-file "${ENV_FILE}" up -d
    ;;

  k8s-standalone|k8s-ha)
    RENDER=""
    for candidate in \
      "${RELEASE_ROOT}/common/scripts/render-templates.sh" \
      "${RELEASE_ROOT}/../common/scripts/render-templates.sh"; do
      [[ -x "${candidate}" ]] && RENDER="${candidate}" && break
    done
    [[ -n "${RENDER}" ]] || { echo "ERROR: render-templates.sh not found" >&2; exit 1; }
    BUILD="${WORK}/build"
    echo ">>> rendering ${WORK}/*.yaml -> ${BUILD}/"
    bash "${RENDER}" --src="${WORK}" --dst="${BUILD}" --env-file="${ENV_FILE}"
    # Patch the litellm-config placeholder ConfigMap with the bundled file
    # content so the data section isn't a 2-line stub.
    BUNDLED_CFG="${RELEASE_ROOT}/common/litellm-config.yaml"
    if [[ -f "${BUNDLED_CFG}" && -f "${BUILD}/05-litellm-configmap.yaml" ]]; then
      kubectl --validate=false -n "${NAMESPACE:-agent-platform}" create configmap \
        litellm-config \
        --from-file=config.yaml="${BUNDLED_CFG}" \
        --dry-run=client -o yaml > "${BUILD}/05-litellm-configmap.yaml"
    fi
    echo ">>> kubectl apply -f ${BUILD}/"
    kubectl apply -f "${BUILD}/"
    echo ">>> waiting for rollouts"
    kubectl rollout status deployment/backend  -n "${NAMESPACE:-agent-platform}" --timeout=120s || true
    kubectl rollout status deployment/litellm  -n "${NAMESPACE:-agent-platform}" --timeout=120s || true
    kubectl rollout status deployment/frontend -n "${NAMESPACE:-agent-platform}" --timeout=120s || true
    if [[ "${FLAVOR}" == "k8s-ha" ]]; then
      echo ">>> HA: image-load reminder (run on EACH control-plane node if your cluster can't pull from a registry):"
      echo "    sudo ctr -n k8s.io images import $(basename "${RELEASE_ROOT}")/images/images.tar.gz"
    fi
    ;;
esac

# ---------- verify ----------
VERIFY="${RELEASE_ROOT}/scripts/verify.sh"
if [[ -x "${VERIFY}" ]]; then
  bash "${VERIFY}" --flavor="${FLAVOR}"
fi

# ---------- banner ----------
cat <<EOF

────────────────────────────────────────────────────────────────
 Agent Platform installed (flavor=${FLAVOR}).
EOF
case "${FLAVOR}" in
  dc-standalone|dc-distribution)
    cat <<EOF
   litellm admin UI:   http://localhost:4000/ui
   litellm proxy:      http://localhost:4000
   prometheus:         http://localhost:9090
   backend env hints:  LITELLM_BASE_URL=http://localhost:4000 \\
                       LITELLM_MASTER_KEY=<from .env> \\
                       ALLOWED_ORIGINS=http://localhost:5173 \\
                       ADMIN_BOOTSTRAP_PASSWORD=<from .env> \\
                       make run
EOF
    ;;
  k8s-standalone)
    cat <<EOF
   frontend NodePort:  http://<node-ip>:${FRONTEND_NODEPORT:-30080}
   litellm (in-cluster):  http://litellm.${NAMESPACE:-agent-platform}:4000
   backend  (in-cluster): http://backend.${NAMESPACE:-agent-platform}:8080
EOF
    ;;
  k8s-ha)
    cat <<EOF
   ingress host:       ${INGRESS_HOST:-agent-platform.local}
   litellm (in-cluster):  http://litellm.${NAMESPACE:-agent-platform}:4000
   backend  (in-cluster): http://backend.${NAMESPACE:-agent-platform}:8080
EOF
    ;;
esac
cat <<EOF
────────────────────────────────────────────────────────────────
EOF