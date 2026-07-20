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

check_http "http://localhost:4000/health/liveliness" "litellm liveliness"
check_http "http://localhost:9090/-/ready"            "prometheus ready"

if (( fail == 0 )); then
  echo ">>> verify OK (flavor=dc-distribution)"
else
  echo ">>> verify FAILED (flavor=dc-distribution)" >&2
fi
exit "${fail}"