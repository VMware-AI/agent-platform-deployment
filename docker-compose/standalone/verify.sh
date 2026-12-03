#!/usr/bin/env bash
# verify.sh — smoke test a dc-standalone install. Returns 0 on success.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

# Load .env so the probes hit the same ports and addresses the install used.
# install.sh exports it already (it runs with `set -a`), but verify.sh is also
# documented as a standalone smoke test — without this the port knobs would
# silently fall back to their defaults and probe the wrong ports.
#
# Precedence matches docker compose: the shell environment wins over .env, so
# `EXTERNAL_IP=10.0.0.5 ./verify.sh` still overrides the installed value.
if [[ -f "${SCRIPT_DIR}/.env" ]]; then
  while IFS= read -r _env_line; do
    case "${_env_line}" in
      ''|'#'*) continue ;;
    esac
    _env_key="${_env_line%%=*}"
    [[ "${_env_key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    [[ -z "${!_env_key+x}" ]] || continue
    export "${_env_line}"
  done < "${SCRIPT_DIR}/.env"
  unset _env_line _env_key
fi

fail=0
note() { echo "    $*" >&2; }

check_container_up() {
  local name="$1"
  if docker inspect -f '{{.State.Running}}' "${name}" 2>/dev/null | grep -q true; then
    echo "  ✓ container ${name} running"
  else
    echo "  ✗ container ${name} not running"
    fail=1
  fi
}

check_http() {
  local url="$1" label="$2" insecure="${3:-}"
  # insecure=1 → skip TLS verification (self-signed cert, e.g. the
  # marketplace-api endpoint which reuses the console's self-signed cert).
  if [[ "${insecure}" == "1" ]]; then
    if curl -fsSk --max-time 5 "${url}" >/dev/null 2>&1; then
      echo "  ✓ ${label} (${url})"
    else
      echo "  ✗ ${label} (${url})"
      fail=1
    fi
    return
  fi
  if curl -fsS --max-time 5 "${url}" >/dev/null 2>&1; then
    echo "  ✓ ${label} (${url})"
  else
    echo "  ✗ ${label} (${url})"
    fail=1
  fi
}

echo "verify: dc-standalone"
for c in litellm postgres redis litellm-prometheus \
         agent-platform-backend agent-platform-console grafana otel-collector \
         marketplace-api; do
  check_container_up "$c"
done

# otel-collector OTLP/HTTP receiver — probe the TCP port only (no
# /-/ready endpoint exposed; the contrib image is distroless). Any HTTP
# response proves the listener is up and speaking HTTP: the collector
# answers 200 to an empty protobuf body (an empty ExportTraceServiceRequest
# is a valid message) and 400/415 to a malformed one — collector 0.110.0
# does NOT reject the empty body the way older versions did, so only a
# 000 (connection refused / timeout) counts as "not reachable".
otelp_probe="$(curl -sS -o /dev/null -w '%{http_code}' \
  --max-time 3 -X POST -H 'Content-Type: application/x-protobuf' \
  --data-binary '' http://127.0.0.1:4318/v1/traces 2>/dev/null || echo 000)"
case "${otelp_probe}" in
  2*|4*|5*) echo "  ✓ otel-collector OTLP/HTTP receiver listening on 127.0.0.1:4318 (probe=${otelp_probe})" ;;
  *)     echo "  ✗ otel-collector OTLP/HTTP receiver not reachable (probe=${otelp_probe})"; fail=1 ;;
esac
# jsonl smoke — warning (not failure) on a fresh install with no requests yet.
SHARED_JSONL="${SCRIPT_DIR}/manifests/shared-spans/requestlog-spans.jsonl"
if [[ -f "${SHARED_JSONL}" && -s "${SHARED_JSONL}" ]]; then
  echo "  ✓ requestlog jsonl present (${SHARED_JSONL})"
else
  echo "  ⚠ requestlog jsonl missing or empty (${SHARED_JSONL}) — fire a litellm request to populate"
fi

check_http "http://localhost:4000/health/liveliness" "litellm liveliness"

# marketplace-api — /api/v1/health is the only anonymous endpoint (the router
# mounts it outside the Basic Auth group). It serves HTTPS with the console's
# self-signed cert → skip TLS verification. Bound to BIND_IP (not loopback),
# so probe the EXTERNAL_IP side like prometheus/console do.
MK_HOST="${EXTERNAL_IP:-127.0.0.1}"
check_http "https://${MK_HOST}:${MARKETPLACE_PORT:-8443}/api/v1/health" "marketplace-api health" 1
# Prom + console + grafana are bound to EXTERNAL_IP (not loopback) when
# set in .env, so verify against that IP rather than localhost.
PROM_HOST="${EXTERNAL_IP:-127.0.0.1}"
check_http "http://${PROM_HOST}:9090/-/ready"            "prometheus ready"
# Verify prometheus is actually scraping litellm (requires bearer auth + the
# rendered prometheus.yml). 1 = "up", 0 = "down" or unknown.
#
# On a cold start litellm needs ~20-40s to migrate its schema, and
# prometheus's first scrape of it fails until then — so poll for the scrape
# to land instead of reporting a false failure on every fresh install. The
# `|| true` also keeps a not-yet-listening prometheus from tripping
# `set -o pipefail` and killing the script instead of reporting a failure.
up_targets=0
for _ in $(seq 1 30); do
  up_targets="$(curl -fsS --max-time 5 "http://${PROM_HOST}:9090/api/v1/targets?state=active" 2>/dev/null \
                | grep -o '"health":"up"' | wc -l | tr -d ' ' || true)"
  [[ "${up_targets}" =~ ^[0-9]+$ ]] || up_targets=0
  if [[ "${up_targets}" -ge 2 ]]; then break; fi
  sleep 2
done
if [[ "${up_targets}" -ge 2 ]]; then
  echo "  ✓ prometheus scraping 2+ active targets (incl. litellm + self)"
else
  echo "  ✗ prometheus has only ${up_targets} active up-target (need ≥2)"
  fail=1
fi
check_http "http://localhost:${BACKEND_PORT:-8080}/healthz" "backend liveness (/healthz)"
# /healthz is pure liveness — it answers 200 even when the database is
# unreachable. /healthz/ready actually queries the database and redis, so it
# is the probe that catches a credential drift (see the postgres check below).
check_http "http://localhost:${BACKEND_PORT:-8080}/healthz/ready" "backend readiness (database + redis reachable)"

# --- postgres credential drift -------------------------------------------
# The postgres image applies POSTGRES_PASSWORD only when it initialises the
# volume; every later boot ignores it. A rotated password in .env therefore
# leaves the live database on the old one and the stack fails with
# "password authentication failed" / Prisma P1000. Two probes:
#   1) the running container's env vs .env → the container was never recreated
#   2) an authenticated connection over the docker network (the scram path)
#      → the live database itself rejects the password
pg_running="$(docker inspect -f '{{.State.Running}}' postgres 2>/dev/null || echo false)"
if [[ "${pg_running}" == "true" ]]; then
  env_pw="$(grep -E '^POSTGRES_PASSWORD=' "${SCRIPT_DIR}/.env" 2>/dev/null | head -1 | cut -d= -f2- || true)"
  ctr_pw="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' postgres 2>/dev/null \
            | grep -E '^POSTGRES_PASSWORD=' | head -1 | cut -d= -f2- || true)"
  if [[ -n "${env_pw}" && -n "${ctr_pw}" && "${env_pw}" != "${ctr_pw}" ]]; then
    echo "  ✗ the postgres container still runs with the PREVIOUS POSTGRES_PASSWORD"
    echo "      (run './install.sh up' to recreate it and align the database)"
    fail=1
  else
    # Connect to the container's own address — NOT 127.0.0.1, which pg_hba
    # exempts with `trust` and would never check the password. The password is
    # expanded inside the container so it stays out of the host's process list.
    pg_ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' postgres 2>/dev/null \
             | awk '{print $1}')"
    if [[ -z "${pg_ip}" ]]; then
      echo "  ⚠ could not determine the postgres container IP — skipping the auth probe"
    elif docker exec postgres sh -c \
        'PGPASSWORD="$POSTGRES_PASSWORD" psql -h "$1" -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "select 1"' \
        sh "${pg_ip}" >/dev/null 2>&1; then
      echo "  ✓ postgres accepts the .env password over the network path"
    else
      echo "  ✗ postgres REJECTS the .env password (POSTGRES_PASSWORD does not match the volume)"
      fail=1
    fi
  fi
fi
# Console + grafana are bound to EXTERNAL_IP (not loopback) when set.
# The console always serves HTTPS in this flavor, on CONSOLE_HTTPS_PORT
# (container-internal 443). It uses the self-signed cert → skip verification.
check_http "https://${PROM_HOST}:${CONSOLE_HTTPS_PORT:-443}/"  "console reachable (EXTERNAL_IP)" 1
# Also test console from inside the docker network (avoids Mac/OrbStack
# quirks where a specific EXTERNAL_IP bind may not be reachable from host
# even when the container is up). The console is HTTPS-only (SSL_REDIRECT
# forces http→https on :80), so the in-network probe must follow the
# redirect AND skip cert verification (self-signed cert). Use curl -k -L
# instead of wget (busybox wget has no insecure flag).
#
# The in-network URL uses the CONTAINER-internal port (443) — CONSOLE_HTTPS_PORT
# is a host port and means nothing inside the docker network. Skip the
# plain-HTTP :80 entry point here: its 301 target is the *public* HTTPS port,
# which an in-network client cannot resolve.
if docker exec grafana curl -ksS -L -o /dev/null -w '%{http_code}' \
     --max-time 5 "https://console:443/" 2>/dev/null | grep -q '^200$'; then
  echo "  ✓ console reachable in docker network"
else
  echo "  ✗ console NOT reachable in docker network"
  fail=1
fi
check_http "http://${PROM_HOST}:3000/api/health"          "grafana health"

if (( fail == 0 )); then
  echo ">>> verify OK (flavor=dc-standalone)"
else
  echo ">>> verify FAILED (flavor=dc-standalone)" >&2
fi
exit "${fail}"