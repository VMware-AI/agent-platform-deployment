#!/usr/bin/env bash
# generate-secrets.sh — produce a deployable .env from common/env.example,
# filling every secret with a strong random value. The output file is intended
# for the operator's local use only — it MUST be gitignored and never shared.
#
# Usage:
#   generate-secrets.sh [output-file]
#     output-file defaults to ./.env (in the current directory).
#
# What it does:
#   - copies common/env.example
#   - overwrites the secret values with `openssl rand -hex 16` (32 chars hex)
#   - sets LITELLM_MASTER_KEY to a properly-prefixed `sk-<rand>` value
#   - leaves image refs, ports, namespaces, and HA hostnames untouched (the
#     operator edits those by hand)
#
# Exit codes: 0 OK, 1 template missing, 2 openssl not found, 3 output unwritable.

set -euo pipefail

OUT="${1:-./.env}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="${SCRIPT_DIR}/../env.example"

[[ -f "${TEMPLATE}" ]] || { echo "ERROR: template not found: ${TEMPLATE}" >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "ERROR: openssl not found" >&2; exit 2; }

rand_hex() { openssl rand -hex "$1"; }

# 1) Copy the template as the starting point.
cp "${TEMPLATE}" "${OUT}"

# 2) Overwrite secret fields. The sed expressions match the exact format in
#    common/env.example; if you change the template, update these too.
sed -i.bak \
  -e "s|^LITELLM_MASTER_KEY=.*|LITELLM_MASTER_KEY=sk-local-$(rand_hex 16)|" \
  -e "s|^LITELLM_SALT_KEY=.*|LITELLM_SALT_KEY=$(rand_hex 24)|" \
  -e "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=$(rand_hex 24)|" \
  -e "s|^ADMIN_BOOTSTRAP_PASSWORD=.*|ADMIN_BOOTSTRAP_PASSWORD=$(rand_hex 16)|" \
  "${OUT}"
rm -f "${OUT}.bak"

# 3) Tighten file permissions.
chmod 600 "${OUT}"

echo ">>> wrote ${OUT} (mode 600) with random secrets"
echo "    review with:  grep -E '(_KEY|_PASSWORD|_SALT)=' ${OUT}"