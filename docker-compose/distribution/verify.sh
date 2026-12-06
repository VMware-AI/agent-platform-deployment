#!/usr/bin/env bash
# verify.sh — smoke test a dc-distribution install. Returns 0 on success.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

fail=0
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
  local url="$1" label="$2"
  if curl -fsS --max-time 5 "${url}" >/dev/null 2>&1; then
    echo "  ✓ ${label} (${url})"
  else
    echo "  ✗ ${label} (${url})"
    fail=1
  fi
}

echo "verify: dc-distribution"
echo "  parent stack (agent-platform project):"
for c in agent-postgres agent-redis; do
  check_container_up "$c"
done
echo "  litellm substack (agent-platform-litellm project):"
for c in litellm litellm-postgres litellm-redis litellm-prometheus; do
  check_container_up "$c"
done

check_http "http://localhost:9090/-/ready"            "prometheus ready"

# litellm runs its ent migrations on first boot and needs ~30-60s before
# /health/liveliness answers, so a cold install would report a false failure.
# Poll for it (bounded) rather than checking once.
litellm_up=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 5 "http://localhost:4000/health/liveliness" >/dev/null 2>&1; then
    litellm_up=1; break
  fi
  sleep 2
done
if [[ "${litellm_up}" -eq 1 ]]; then
  echo "  ✓ litellm liveliness (http://localhost:4000/health/liveliness)"
else
  echo "  ✗ litellm liveliness (http://localhost:4000/health/liveliness)"
  fail=1
fi

# Verify prometheus is actually scraping litellm. That needs the rendered
# prometheus.yml with the bearer token — without it litellm answers /metrics
# with 401 and the target stays DOWN while the stack looks healthy.
#
# On a cold start litellm needs ~20-40s to migrate its schema and
# prometheus's first scrape of it fails until then — so poll for the scrape
# to land instead of reporting a false failure on every fresh install. The
# `|| true` also keeps a not-yet-listening prometheus from tripping
# `set -o pipefail` and killing the script instead of reporting a failure.
up_targets=0
for _ in $(seq 1 30); do
  up_targets="$(curl -fsS --max-time 5 "http://localhost:9090/api/v1/targets?state=active" 2>/dev/null \
                | grep -o '"health":"up"' | wc -l | tr -d ' ' || true)"
  [[ "${up_targets}" =~ ^[0-9]+$ ]] || up_targets=0
  if [[ "${up_targets}" -ge 2 ]]; then break; fi
  sleep 2
done
if [[ "${up_targets}" -ge 2 ]]; then
  echo "  ✓ prometheus scraping 2+ active targets (incl. litellm + self)"
else
  echo "  ✗ prometheus has only ${up_targets} active up-target (need ≥2)"
  echo "      (the litellm target needs the bearer token in config/prometheus.yml)"
  fail=1
fi

if (( fail == 0 )); then
  echo ">>> verify OK (flavor=dc-distribution)"
else
  echo ">>> verify FAILED (flavor=dc-distribution)" >&2
fi
exit "${fail}"