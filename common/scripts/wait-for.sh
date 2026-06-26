#!/usr/bin/env bash
# Wait for a TCP endpoint to accept connections, with timeout.
#
# Usage:
#   wait-for.sh <host> <port> [--timeout=<seconds>] [--interval=<seconds>] [--cmd=<probe>]
#
# Default probe is `bash -c "</dev/tcp/<host>/<port>"`. Override `--cmd` for HTTP
# health-checks, e.g. `--cmd='curl -fsS http://%s:%s/health/liveleness'`.

set -euo pipefail

HOST="${1:-}"
PORT="${2:-}"
shift 2 || true

TIMEOUT=120
INTERVAL=2
PROBE=""
for arg in "$@"; do
  case "${arg}" in
    --timeout=*)   TIMEOUT="${arg#*=}"   ;;
    --interval=*)  INTERVAL="${arg#*=}"  ;;
    --cmd=*)       PROBE="${arg#*=}"     ;;
    *) ;;
  esac
done

[[ -z "${HOST}" || -z "${PORT}" ]] && { echo "usage: $0 <host> <port> [--timeout=N] [--interval=N] [--cmd='...']" >&2; exit 2; }

deadline=$(( SECONDS + TIMEOUT ))
echo -n ">>> waiting for ${HOST}:${PORT} (timeout=${TIMEOUT}s) "

while (( SECONDS < deadline )); do
  if [[ -n "${PROBE}" ]]; then
    # %s placeholders substituted with host, port.
    fmt=$(printf '%s' "${PROBE}" | sed "s|%s|${HOST}|;s|%s|${PORT}|")
    if bash -c "${fmt}" >/dev/null 2>&1; then echo " ✓"; exit 0; fi
  else
    if bash -c "</dev/tcp/${HOST}/${PORT}" >/dev/null 2>&1; then echo " ✓"; exit 0; fi
  fi
  echo -n "."
  sleep "${INTERVAL}"
done

echo " TIMEOUT" >&2
exit 1