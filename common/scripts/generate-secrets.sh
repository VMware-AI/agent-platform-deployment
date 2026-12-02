#!/usr/bin/env bash
# generate-secrets.sh — produce a deployable .env from a per-flavor
# .env.example, filling every secret field with a strong random value. The
# output file is intended for the operator's local use only — it MUST be
# gitignored and never shared.
#
# Usage:
#   generate-secrets.sh <output-file> [<template-file>]
#     output-file  defaults to ./.env (in the current directory).
#     template     defaults to ./env.example (in the current directory).
#
# What it does:
#   - copies <template> to <output-file>
#   - overwrites the secret values with `openssl rand -hex 16` (32 chars hex)
#   - sets LITELLM_MASTER_KEY to a properly-prefixed `sk-<rand>` value
#   - generates a 32-byte hex SECRETS_ENCRYPTION_KEY if the template leaves
#     it empty AND writes the same key to .secrets_encryption_key so it can
#     be backed up independently
#   - leaves image refs, ports, namespaces, and HA hostnames untouched (the
#     operator edits those by hand)
#
# Exit codes: 0 OK, 1 template missing, 2 openssl not found, 3 output unwritable.

set -euo pipefail

OUT="${1:-./.env}"
TEMPLATE="${2:-./.env.example}"

[[ -f "${TEMPLATE}" ]] || { echo "ERROR: template not found: ${TEMPLATE}" >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo "ERROR: openssl not found" >&2; exit 2; }

rand_hex() { openssl rand -hex "$1"; }

# rand_password — a password that satisfies the backend's strength policy
# (internal/auth.ValidatePasswordStrength: >= 12 chars AND at least one
# UPPER, one lower and one digit).
#
# Plain hex is NOT enough: `openssl rand -hex` only ever emits [0-9a-f],
# so it can never contain an uppercase character. The backend rejects it
# with "password must include upper, lower, and digit characters" and
# retries seeding the admin user forever — the backend then never serves
# /healthz and the whole stack looks half-dead.
rand_password() {
  local pw
  for _ in 1 2 3 4 5; do
    # Trimming with ${pw:0:N} rather than `head` keeps the pipeline free of
    # a SIGPIPE (which `set -o pipefail` would turn into a hard failure).
    pw="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9')"
    pw="${pw:0:24}"
    if [[ ${#pw} -ge 12 \
       && -n "$(printf '%s' "${pw}" | tr -dc 'A-Z')" \
       && -n "$(printf '%s' "${pw}" | tr -dc 'a-z')" \
       && -n "$(printf '%s' "${pw}" | tr -dc '0-9')" ]]; then
      printf '%s' "${pw}"
      return 0
    fi
  done
  # Deterministic fallback — still policy-compliant.
  printf 'Aa1%s' "$(openssl rand -hex 12)"
}

# 1) Copy the template as the starting point.
cp "${TEMPLATE}" "${OUT}"

# 2) Overwrite secret fields. The sed expressions match the exact format in
#    the per-flavor .env.example; if you change a template, update these too.
sed -i.bak \
  -e "s|^LITELLM_MASTER_KEY=.*|LITELLM_MASTER_KEY=sk-local-$(rand_hex 16)|" \
  -e "s|^LITELLM_SALT_KEY=.*|LITELLM_SALT_KEY=$(rand_hex 24)|" \
  -e "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=$(rand_hex 24)|" \
  -e "s|^ADMIN_BOOTSTRAP_PASSWORD=.*|ADMIN_BOOTSTRAP_PASSWORD=$(rand_password)|" \
  -e "s|^MARKETPLACE_API_PASSWORD=.*|MARKETPLACE_API_PASSWORD=$(rand_hex 24)|" \
  "${OUT}"
rm -f "${OUT}.bak"

# 3) Auto-generate SECRETS_ENCRYPTION_KEY if the template left it empty.
#    Mirrors the start.sh / start_backend_docker.sh convention: write the
#    key to BOTH .secrets_encryption_key (so the operator can back it up
#    independently) and to .env (so docker-compose / helm picks it up).
#    Skip the multi-key form (SECRETS_ENCRYPTION_KEYS) — that's set by hand
#    during key rotation, not by this generator.
if grep -qE '^SECRETS_ENCRYPTION_KEY=$' "${OUT}"; then
  KEY_FILE="./.secrets_encryption_key"
  (umask 077 && rand_hex 32 > "${KEY_FILE}")
  chmod 600 "${KEY_FILE}"
  KEY_VALUE="$(cat "${KEY_FILE}")"
  sed -i.bak -e "s|^SECRETS_ENCRYPTION_KEY=$|SECRETS_ENCRYPTION_KEY=${KEY_VALUE}|" "${OUT}"
  rm -f "${OUT}.bak"
  echo "  generated SECRETS_ENCRYPTION_KEY at ${KEY_FILE} (also written into .env)"
fi

# 4) Tighten file permissions.
chmod 600 "${OUT}"

echo ">>> wrote ${OUT} (mode 600) with random secrets"
echo "    review with:  grep -E '(_KEY|_PASSWORD|_SALT|SECRETS_ENCRYPTION_KEY)=' ${OUT}"