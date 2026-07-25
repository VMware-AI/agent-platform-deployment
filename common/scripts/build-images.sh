#!/usr/bin/env bash
# build-images.sh — build an arch-specific offline image bundle.
#
# Usage: build-images.sh <arch> <release-dir> [version]
#   <arch>         linux/amd64 | linux/arm64
#   <release-dir>  e.g. dist/agent-platform-images-0.0.1-amd64
#                  (must NOT exist; created from scratch)
#   [version]      bundle version stamp (default: read from VERSION file)
#
# Reads image refs from origin-images-list.txt, pulls each at the given
# arch, saves to images/images.tar, gzips, sha256sums, writes a fresh
# manifest.yaml under <release-dir>, and tars up the whole <release-dir>
# as dist/<release-basename>.tar.gz.
#
# Used by `make package-images-amd64` / `package-images-arm64`. Both
# targets invoke this same script with different arch + dir.

set -euo pipefail

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' | tr -d '\r'
  exit "${1:-1}"
}

if [[ $# -lt 2 || "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage 0
fi

ARCH="$1"
RELEASE_DIR="$2"
VERSION="${3:-}"

case "${ARCH}" in
  linux/amd64) ARCH_LABEL="amd64" ;;
  linux/arm64) ARCH_LABEL="arm64" ;;
  *)
    echo "ERROR: unsupported arch '${ARCH}' (want linux/amd64 or linux/arm64)" >&2
    exit 1
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${SOURCE:-${BASH_SOURCE[0]}}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
cd "${REPO_ROOT}"

# Default version from VERSION file.
if [[ -z "${VERSION}" ]]; then
  VERSION="$(tr -d '[:space:]' < "${REPO_ROOT}/VERSION" 2>/dev/null || true)"
  [[ -z "${VERSION}" ]] && VERSION="dev"
fi

if [[ ! -s origin-images-list.txt ]]; then
  echo "ERROR: origin-images-list.txt is empty or missing at ${REPO_ROOT}" >&2
  exit 1
fi

# Fresh release directory.
rm -rf "${RELEASE_DIR}"
mkdir -p "${RELEASE_DIR}/images"

# Collect image refs.
IMAGES=( )
while IFS= read -r line || [[ -n "${line}" ]]; do
  [[ -z "${line}" || "${line}" == \#* ]] && continue
  IMAGES+=( "${line}" )
done < origin-images-list.txt

if [[ ${#IMAGES[@]} -eq 0 ]]; then
  echo "ERROR: no images parsed from origin-images-list.txt" >&2
  exit 1
fi

echo ">>> building offline image bundle (arch=${ARCH}, version=${VERSION})"
echo "    images:"
printf '      %s\n' "${IMAGES[@]}"

echo ">>> pulling (--platform=${ARCH})"
for img in "${IMAGES[@]}"; do
  echo "    ${img}"
  docker pull --platform="${ARCH}" "${img}"
done

echo ">>> saving to ${RELEASE_DIR}/images/images.tar"
# `docker save --platform` filters to a single arch — without this, on arm64
# hosts docker saves whatever's in the local cache (typically arm64) even
# after `pull --platform=linux/amd64`.
docker save --platform="${ARCH}" -o "${RELEASE_DIR}/images/images.tar" "${IMAGES[@]}"

echo ">>> gzipping"
gzip -f "${RELEASE_DIR}/images/images.tar"

echo ">>> sha256sum"
(cd "${RELEASE_DIR}/images" && sha256sum images.tar.gz > SHA256SUMS)
SHA="$(awk '{print $1}' "${RELEASE_DIR}/images/SHA256SUMS")"
echo "    sha256=${SHA}"

echo ">>> writing ${RELEASE_DIR}/manifest.yaml"
cat > "${RELEASE_DIR}/manifest.yaml" <<EOF
# Offline image bundle manifest.
# Bundled into agent-platform-images-${VERSION}-${ARCH_LABEL}.tar.gz alongside
# images/images.tar.gz. install.sh reads the matching bundle per host arch.

flavor: images-${ARCH_LABEL}
arch: ${ARCH}
version: "${VERSION}"
images:
  count: ${#IMAGES[@]}
  bundle: ./images/images.tar.gz
  sha256: "${SHA}"

# Image refs included in this bundle (mirrors origin-images-list.txt).
refs:
$(printf '  - %s\n' "${IMAGES[@]}")
EOF

echo ">>> tarring"
TARBALL_NAME="$(basename "${RELEASE_DIR}")"
TARBALL_DIR="$(dirname "${RELEASE_DIR}")"
# COPYFILE_DISABLE=1 suppresses macOS ._* AppleDouble files;
# --no-xattrs strips pax LIBARCHIVE.xattr.* headers so GNU tar on Linux
# doesn't print "Ignoring unknown extended header keyword" warnings.
(cd "${TARBALL_DIR}" && COPYFILE_DISABLE=1 tar --no-xattrs -czf "${TARBALL_NAME}.tar.gz" "${TARBALL_NAME}")

echo ">>> built: ${TARBALL_DIR}/${TARBALL_NAME}.tar.gz"
echo "    size: $(du -h "${TARBALL_DIR}/${TARBALL_NAME}.tar.gz" | awk '{print $1}')"
echo "    sha256: ${SHA}"