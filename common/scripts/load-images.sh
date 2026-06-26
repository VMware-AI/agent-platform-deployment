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

# 2) Decompress if needed.
if [[ ! -f "${BUNDLE_TAR}" && -f "${BUNDLE_GZ}" ]]; then
  echo ">>> gunzip ${BUNDLE_GZ} -> ${BUNDLE_TAR}"
  gunzip -k -c "${BUNDLE_GZ}" > "${BUNDLE_TAR}"
fi

# 3) Load.
echo ">>> docker load -i ${BUNDLE_TAR}"
docker load -i "${BUNDLE_TAR}"

echo ">>> loaded images:"
docker images --format '  {{.Repository}}:{{.Tag}}  ({{.ID}})'