#!/usr/bin/env bash
# Preflight checks before any install step.
#   - Tooling: docker (required), docker compose / kubectl (flavor-dependent).
#   - Resources: warn if <5GB free on /var.
#   - Arch: warn if host arch != requested ARCH (manifests only ship one arch).
#
# Usage:
#   preflight.sh [--flavor=<dc-standalone|dc-distribution|k8s-standalone|k8s-ha>] [--arch=<os/arch>]

set -euo pipefail

FLAVOR=""
ARCH="linux/amd64"
for arg in "$@"; do
  case "${arg}" in
    --flavor=*)  FLAVOR="${arg#*=}" ;;
    --arch=*)    ARCH="${arg#*=}"   ;;
    *) echo "WARN: unknown arg ${arg}" ;;
  esac
done

err() { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARN:  $*" >&2; }

# --- docker ---
command -v docker >/dev/null 2>&1 || err "docker not installed"
docker info >/dev/null 2>&1         || err "docker daemon not reachable (is the daemon running?)"

# --- flavor-specific tools ---
case "${FLAVOR}" in
  k8s-standalone|k8s-ha)
    command -v kubectl >/dev/null 2>&1 || err "kubectl not installed (required for ${FLAVOR})"
    kubectl version --client >/dev/null 2>&1 || err "kubectl cannot reach a cluster (run after kubeconfig is set up)"
    command -v helm >/dev/null 2>&1 || warn "helm not installed (only required if you use the helm/ flavor)"
    ;;
  dc-standalone|dc-distribution|"")
    docker compose version >/dev/null 2>&1 || err "docker compose plugin not installed"
    ;;
esac

# --- arch check (best-effort) ---
HOST_ARCH="$(uname -m)"
case "${HOST_ARCH}" in
  x86_64)  HOST_ARCH="amd64" ;;
  aarch64) HOST_ARCH="arm64" ;;
esac
REQUESTED="${ARCH##*/}"
if [[ "${HOST_ARCH}" != "${REQUESTED}" ]]; then
  warn "host arch (${HOST_ARCH}) != requested ARCH (${REQUESTED}) — bundle will only work for the requested arch"
fi

# --- disk space (very rough, in KB) ---
if command -v df >/dev/null; then
  FREE_KB="$(df -Pk /var 2>/dev/null | awk 'NR==2 {print $4}')"
  if [[ -n "${FREE_KB}" && "${FREE_KB}" -lt 5242880 ]]; then
    warn "less than 5GB free on /var (${FREE_KB}KB) — image bundle + database may not fit"
  fi
fi

echo ">>> preflight OK (flavor=${FLAVOR:-<unset>}, arch=${ARCH})"