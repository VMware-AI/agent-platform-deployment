#!/usr/bin/env bash
# Load the offline image bundle produced by the Makefile.
#   - Verifies SHA256 (if SHA256SUMS exists next to the bundle).
#   - Calls `docker load -i` so the images become visible to docker / kind /
#     minikube / k3d / etc.
#
# Usage:
#   load-images.sh <images.tar.gz> [<images.tar>]
#
# If the bundle was already extracted (just `images.tar`), pass it as the second
# argument and skip the gunzip step.
#
# Per-arch bundles (since 0.0.x):
#   <release-root>/manifest.yaml carries `arch: linux/amd64|linux/arm64`.
#   When this file is present, the script warns if the bundle arch doesn't
#   match the docker host's architecture. Non-blocking — emulation layers
#   (qemu-user, OrbStack) make cross-arch loads legitimate, so we warn loudly
#   but exit 0.

set -euo pipefail

BUNDLE_GZ="${1:-images/images.tar.gz}"
BUNDLE_TAR="${2:-}"

if [[ -z "${BUNDLE_TAR}" ]]; then
  case "${BUNDLE_GZ}" in
    *.tar.gz|*.tgz) BUNDLE_TAR="${BUNDLE_GZ%.*}" ;;
    *)              BUNDLE_TAR="${BUNDLE_GZ}" ;;
  esac
fi

# 1) Verify SHA256SUMS if present alongside the gz.
DIR="$(dirname "${BUNDLE_GZ}")"
if [[ -f "${DIR}/SHA256SUMS" ]]; then
  echo ">>> verifying SHA256SUMS in ${DIR}"
  (cd "${DIR}" && sha256sum -c SHA256SUMS)
fi

# 2) Arch sanity check (only when the per-arch manifest is present).
#    Layout: <release-root>/manifest.yaml  +  <release-root>/images/images.tar.gz
#    So manifest is one level up from the gz.
RELEASE_ROOT="$(dirname "${DIR}")"
BUNDLE_MANIFEST="${RELEASE_ROOT}/manifest.yaml"
if [[ -f "${BUNDLE_MANIFEST}" ]]; then
  bundle_arch="$(awk -F': *' '/^arch:[[:space:]]*/{print $2; exit}' "${BUNDLE_MANIFEST}" 2>/dev/null || true)"
  docker_arch="$(docker info --format '{{.Architecture}}' 2>/dev/null || true)"
  if [[ -n "${bundle_arch}" && -n "${docker_arch}" ]]; then
    case "${bundle_arch}:${docker_arch}" in
      linux/amd64:x86_64|linux/arm64:aarch64) ;;
      *)
        echo ">>> WARNING: bundle arch=${bundle_arch} but docker host is ${docker_arch} (uname -m=$(uname -m))" >&2
        echo "             images may not run; extract the matching per-arch bundle:" >&2
        echo "               agent-platform-images-<v>-<arch>.tar.gz" >&2
        echo "             (override with LOAD_IMAGES_SKIP_ARCH_CHECK=1 to silence this warning)" >&2
        if [[ "${LOAD_IMAGES_SKIP_ARCH_CHECK:-0}" != "1" ]]; then
          :
        fi
        ;;
    esac
  fi
fi

# 3) Decompress if needed.
if [[ ! -f "${BUNDLE_TAR}" && -f "${BUNDLE_GZ}" ]]; then
  echo ">>> gunzip ${BUNDLE_GZ} -> ${BUNDLE_TAR}"
  gunzip -k -c "${BUNDLE_GZ}" > "${BUNDLE_TAR}"
fi

# 4) Load.
echo ">>> docker load -i ${BUNDLE_TAR}"
docker load -i "${BUNDLE_TAR}"

echo ">>> loaded images:"
docker images --format '  {{.Repository}}:{{.Tag}}  ({{.ID}})'