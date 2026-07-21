#!/usr/bin/env bash
# install.sh — install / manage the dc-standalone flavor.
#
# Auto-detects layout on first run:
#
#   tarball mode    (./manifest.yaml + ./scripts/ + ./manifests/ all present)
#     - Loads images from <sibling>/images/images.tar.gz (or --images=…)
#     - Verifies SHA256 against manifest.yaml
#     - Sets CONFIG_DIR=<SCRIPT_DIR>/config for in-tarball volume paths
#     - Sibling images dir: ../images/images.tar.gz
#
#   source-tree mode (.env.example exists alongside, no tarball markers —
#                    i.e. developer cloned the repo)
#     - Pulls images from the registry via `docker compose pull`
#     - Uses CONFIG_DIR default ../../common (baked into the compose file)
#     - Helper scripts come from ../../common/scripts
#
# Usage:
#   install.sh [up|down|clean|status]
#              [--env-file=<path>] [--images=<path>] [--skip-image-load]
#              [--namespace=<name>]
#
# Sub-actions (default = up):
#   up     bring the stack up (generates .env on first run if missing)
#   down   stop containers, keep volumes
#   clean  stop containers AND wipe named volumes (postgres data etc.)
#   status show container state
#
# Exit codes: 0 OK, 1 preflight / config failed, 2 unsupported flag, 3 apply failed.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

FLAVOR="dc-standalone"
PROJECT_NAME="agent-platform"

ACTION="up"
ENV_FILE=""
SKIP_IMAGE_LOAD=0
IMAGES_GZ=""
IMAGES_GZ_OVERRIDE=0
for arg in "$@"; do
  case "${arg}" in
    up|down|clean|status) ACTION="${arg}" ;;
    --skip-image-load)     SKIP_IMAGE_LOAD=1 ;;
    --env-file=*)          ENV_FILE="${arg#*=}" ;;
    --images=*)            IMAGES_GZ="${arg#*=}" ; IMAGES_GZ_OVERRIDE=1 ;;
    -h|--help)
      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//' | tr -d '\r'
      exit 0 ;;
    *) echo "WARN: unknown arg ${arg}" ;;
  esac
done

# ---------- mode detection ----------
# Tarball markers take priority — only fall back to source-tree when none match.
if [[ -f "${SCRIPT_DIR}/manifest.yaml" \
   && -d "${SCRIPT_DIR}/scripts" \
   && -d "${SCRIPT_DIR}/manifests" ]]; then
  MODE="tarball"
elif [[ -f "${SCRIPT_DIR}/../docker-compose.yml" \
    || -f "${SCRIPT_DIR}/docker-compose.yml" ]]; then
  # Source-tree fallback: detect via the canonical template + compose file.
  MODE="source-tree"
else
  echo "ERROR: cannot detect layout — neither tarball markers nor docker-compose.yml found" >&2
  echo "       (tarball markers: manifest.yaml + scripts/ + manifests/ at script dir)" >&2
  echo "       (source-tree marker: docker-compose.yml in the same dir or one up)" >&2
  exit 1
fi

# ---------- mode-specific paths ----------
case "${MODE}" in
  tarball)
    HELPERS_DIR="${SCRIPT_DIR}/scripts"
    COMPOSE_FILE="${SCRIPT_DIR}/manifests/docker-compose.yml"
    ENV_TEMPLATE="${SCRIPT_DIR}/.env.example"
    CONFIG_DIR="${SCRIPT_DIR}/config"
    IMAGES_GZ_DEFAULT="${SCRIPT_DIR}/../images/images.tar.gz"
    ;;
  source-tree)
    HELPERS_DIR="${SCRIPT_DIR}/../../common/scripts"
    COMPOSE_FILE="${SCRIPT_DIR}/docker-compose.yml"
    # dev template lives alongside (canonical source-of-truth — same file as
    # the tarball ships at <install-root>/.env.example).
    ENV_TEMPLATE="${SCRIPT_DIR}/.env.example"
    CONFIG_DIR=""            # leave unset → compose file's default ../../common wins
    IMAGES_GZ_DEFAULT=""
    ;;
esac

# ---------- down / clean / status ----------
# These actions don't need an .env file (they just call `docker compose down`).
if [[ "${ACTION}" != "up" ]]; then
  : "${ENV_FILE:=${SCRIPT_DIR}/.env}"
  [[ -f "${ENV_FILE}" ]] && { set -a; . "${ENV_FILE}"; set +a; }
  case "${ACTION}" in
    down)
      docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" \
        -p "${PROJECT_NAME}" down
      echo "stack stopped (pg/redis/prom volumes kept)."
      exit 0 ;;
    clean)
      docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" \
        -p "${PROJECT_NAME}" down -v
      echo "stack stopped + all volumes removed."
      exit 0 ;;
    status)
      docker compose -f "${COMPOSE_FILE}" -p "${PROJECT_NAME}" ps
      exit 0 ;;
  esac
fi

# ============================================================================
# Action = up (the rest of the script)
# ============================================================================

# ---------- env file ----------
: "${ENV_FILE:=${SCRIPT_DIR}/.env}"

# P5: explicit --env-file must exist; never silently fall back.
if [[ "${ENV_FILE}" != "${SCRIPT_DIR}/.env" && ! -f "${ENV_FILE}" ]]; then
  echo "ERROR: --env-file=${ENV_FILE} does not exist" >&2
  echo "       (drop the flag to auto-generate from .env.example, or create the file first)" >&2
  exit 1
fi
if [[ ! -f "${ENV_FILE}" ]]; then
  if [[ ! -f "${ENV_TEMPLATE}" ]]; then
    echo "ERROR: no .env found and no template at ${ENV_TEMPLATE}" >&2
    exit 1
  fi
  echo ">>> no .env found; generating one from ${ENV_TEMPLATE}"
  bash "${HELPERS_DIR}/generate-secrets.sh" "${ENV_FILE}" "${ENV_TEMPLATE}"
fi

chmod 600 "${ENV_FILE}"
set -a; . "${ENV_FILE}"; set +a
echo ">>> flavor=${FLAVOR}, env=${ENV_FILE}, mode=${MODE}"

# ---------- helper functions (defined upfront so they're available to all
#          later validation/compat blocks) ----------
# Replace or append a KEY=VALUE line in a .env-style file. Avoids sed's
# delimiter issues with values containing "/".
set_env_var() {
  local key="$1" value="$2" file="$3"
  if grep -q "^${key}=" "${file}" 2>/dev/null; then
    awk -v k="${key}" -v v="${value}" '
      BEGIN { found=0 }
      $0 ~ "^" k "=" { print k "=" v; found=1; next }
      { print }
      END { if (!found) print k "=" v }
    ' "${file}" > "${file}.tmp" && mv "${file}.tmp" "${file}"
  else
    printf '\n%s=%s\n' "${key}" "${value}" >> "${file}"
  fi
}

# ---------- backwards compat: strip legacy registry prefix from image vars ----------
# Earlier versions of .env.example had full image refs like
# LITELLM_IMAGE=quay.io/vmware-ai/litellm:v1.89.4. The new format splits
# this into IMAGE_REGISTRY + repo:tag (see compose: ${IMAGE_REGISTRY}/${LITELLM_IMAGE}).
# If an existing .env still has the old full format, strip the prefix so
# compose doesn't build "quay.io/vmware-ai/quay.io/vmware-ai/...", and
# persist the normalized form back to .env so subsequent manual `docker
# compose` invocations work without re-running install.sh.
normalize_legacy_image_vars() {
  local prefix="${IMAGE_REGISTRY:-quay.io/vmware-ai}/"
  local changed=0
  for var in LITELLM_IMAGE BACKEND_IMAGE CONSOLE_IMAGE POSTGRES_IMAGE REDIS_IMAGE PROMETHEUS_IMAGE; do
    local val="${!var:-}"
    [[ -z "${val}" ]] && continue
    if [[ "${val}" == "${prefix}"* ]]; then
      local stripped="${val#"${prefix}"}"
      printf -v "${var}" '%s' "${stripped}"
      echo ">>> ${var}: stripped legacy '${prefix}' prefix (now: ${stripped})"
      set_env_var "${var}" "${stripped}" "${ENV_FILE}"
      changed=1
    fi
  done
  return 0
}
normalize_legacy_image_vars

# ---------- validate EXTERNAL_IP ----------
# EXTERNAL_IP is the host IP the console + Prometheus bind to for external
# access. install.sh refuses placeholder / loopback / wildcard values so the
# operator gets a clear error up-front, not a silent CORS-broken install.
validate_external_ip() {
  local ip="${EXTERNAL_IP:-}"
  if [[ -z "${ip}" ]]; then
    cat >&2 <<EOF
ERROR: EXTERNAL_IP is not set in .env
       EXTERNAL_IP must be a real server IP address that browsers and
       monitoring tools can reach. The console and Prometheus bind to this
       address so external traffic can reach them.

       Examples:
         EXTERNAL_IP=192.168.1.42     # single NIC, LAN IP
         EXTERNAL_IP=10.0.0.5        # private cloud instance
         EXTERNAL_IP=my.host.com     # public DNS hostname

       Reject-list (these won't work):
         0.0.0.0      (any-address; operator can't tell which URL to use)
         127.x.x.x     (loopback; only this host can reach it)
         localhost     (resolves to 127.0.0.1)
         ::1           (IPv6 loopback)

       Edit .env and set EXTERNAL_IP, then re-run ./install.sh.
EOF
    return 1
  fi
  # Case-insensitive reject-list for placeholder / loopback / wildcard.
  # Use tr (portable) instead of ${ip,,} which requires bash 4.2+.
  local lc
  lc="$(printf '%s' "${ip}" | tr '[:upper:]' '[:lower:]')"
  case "${lc}" in
    localhost|0.0.0.0)
      echo "ERROR: EXTERNAL_IP='${ip}' is not a real server IP" >&2
      echo "       (bind-all / loopback addresses leave the operator guessing which URL to use)" >&2
      return 1 ;;
    127.*|::1|::)
      echo "ERROR: EXTERNAL_IP='${ip}' is a loopback address — use a real server IP" >&2
      return 1 ;;
  esac
  # Accept IPv4 dotted-quad OR DNS hostname (RFC 1123-ish). Hostnames allow
  # public DNS names; resolved IPs are not validated here (that's what
  # ALLOWED_ORIGINS lets the operator override anyway).
  local is_ipv4=0 is_hostname=0
  if [[ "${ip}" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
    is_ipv4=1
  fi
  if [[ "${ip}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*\.[A-Za-z]{2,}$ ]]; then
    is_hostname=1
  fi
  if (( is_ipv4 == 0 && is_hostname == 0 )); then
    echo "ERROR: EXTERNAL_IP='${ip}' is not a valid IPv4 address or hostname" >&2
    return 1
  fi
  return 0
}
validate_external_ip || exit 1

# ---------- auto-fill critical secrets ----------
# The operator-facing .env.example deliberately omits *_KEY / *_PASSWORD vars
# to keep the file minimal. install.sh fills them in if absent / empty, with
# strong random values. Operator-supplied non-empty values are preserved.
ensure_secret() {
  local key="$1"
  local current="${!key:-}"
  [[ -n "$current" ]] && return 0
  local val
  case "$key" in
    # User-facing password fields need mixed case + digits (backend enforces
    # upper+lower+digit complexity). base64 gives mixed case + digits + a few
    # symbols; strip the symbols to keep the value shell-safe in .env.
    ADMIN_BOOTSTRAP_PASSWORD) val="$(openssl rand -base64 24 | tr -d '/+=' | head -c 24)" ;;
    LITELLM_MASTER_KEY)         val="sk-local-$(openssl rand -base64 24 | tr -d '/+=' | head -c 24)" ;;
    # Cryptographic keys don't have a complexity policy (they're not user passwords).
    LITELLM_SALT_KEY)         val="$(openssl rand -hex 24)" ;;
    POSTGRES_PASSWORD)        val="$(openssl rand -hex 24)" ;;
    SECRETS_ENCRYPTION_KEY)   val="$(openssl rand -hex 32)" ;;
    *)                        val="$(openssl rand -hex 32)" ;;
  esac
  set_env_var "$key" "$val" "${ENV_FILE}"
  printf -v "$key" '%s' "$val"
  echo ">>> ${key}: auto-generated"
  # Also write to .secrets_encryption_key for the key specifically, mirroring
  # the legacy backup-file convention.
  if [[ "$key" == "SECRETS_ENCRYPTION_KEY" ]]; then
    (umask 077 && printf '%s\n' "$val" > "${SCRIPT_DIR}/.secrets_encryption_key")
  fi
}
ensure_secret LITELLM_MASTER_KEY
ensure_secret LITELLM_SALT_KEY
ensure_secret POSTGRES_PASSWORD
ensure_secret ADMIN_BOOTSTRAP_PASSWORD
ensure_secret SECRETS_ENCRYPTION_KEY

# docker-compose's `${VAR:-default}` only falls back to default when VAR is
# UNSET. If .env is missing the key (or has it as empty), compose warns
# "Defaulting to a blank string" and passes empty to the container, which
# is fatal for POSTGRES_USER (causes "User `` was denied access"). Make
# sure the keys are present with their default values.
ensure_default() {
  local key="$1" default="$2"
  if ! grep -qE "^${key}=" "${ENV_FILE}"; then
    set_env_var "$key" "${default}" "${ENV_FILE}"
    echo ">>> ${key}: not in .env — set to default '${default}'"
  fi
}
ensure_default POSTGRES_USER agentplatform_user
ensure_default POSTGRES_DB     agentplatform

# ---------- TLS cert (frontend HTTPS) ----------
# The console image handles TLS termination + 80→443 redirect internally; this
# deployment always runs with SSL on (hardcoded in compose). install.sh only
# owns the cert files on the host:
#   - if ${SSL_CERT_PATH} / ${SSL_KEY_PATH} point at existing files (customer-
#     supplied), use them verbatim;
#   - else generate a self-signed cert for EXTERNAL_IP (SAN includes IP and
#     localhost so the browser accepts it for both the external address and
#     127.0.0.1 curls).
#
# Files land at ${SSL_CERT_PATH} / ${SSL_KEY_PATH} (defaults:
# ${SCRIPT_DIR}/certs/tls.crt / tls.key) and are bind-mounted individually
# into the console container at /etc/nginx/certs/tls.{crt,key} (read-only).
# Generated once on first run, then reused — re-generating would invalidate
# already-pinned browser exceptions.
ensure_tls_cert() {
  local cert_file="${SSL_CERT_PATH:-${SCRIPT_DIR}/certs/tls.crt}"
  local key_file="${SSL_KEY_PATH:-${SCRIPT_DIR}/certs/tls.key}"
  local cert_dir
  cert_dir="$(dirname "${cert_file}")"

  mkdir -p "${cert_dir}"
  chmod 700 "${cert_dir}"

  if [[ -f "${cert_file}" && -f "${key_file}" ]]; then
    echo ">>> TLS cert+key present (using as-is):"
    echo "      cert: ${cert_file}"
    echo "      key:  ${key_file}"
  else
    if ! command -v openssl >/dev/null 2>&1; then
      echo "ERROR: openssl not found — required for self-signed cert generation" >&2
      echo "       install openssl, or pre-place your own cert at SSL_CERT_PATH" >&2
      exit 1
    fi

    # EXTERNAL_IP can be an IPv4 literal or a DNS hostname; the SAN must use
    # the matching type (IP: vs DNS:) or Chrome/Firefox/Safari all reject.
    # localhost / 127.0.0.1 are always added so curl -k from the host works
    # for smoke tests.
    local san
    if [[ "${EXTERNAL_IP}" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
      san="IP:${EXTERNAL_IP},IP:127.0.0.1,DNS:localhost"
    else
      san="DNS:${EXTERNAL_IP},DNS:localhost,IP:127.0.0.1"
    fi

    echo ">>> TLS cert missing — generating self-signed for EXTERNAL_IP=${EXTERNAL_IP}"
    (umask 077 && openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
      -keyout "${key_file}" \
      -out    "${cert_file}" \
      -subj   "/CN=${EXTERNAL_IP}" \
      -addext "subjectAltName=${san}" >/dev/null 2>&1)
    chmod 600 "${key_file}"
    echo ">>> self-signed cert written:"
    echo "      cert: ${cert_file}"
    echo "      key:  ${key_file}"
    echo "      SAN:  ${san}"
    echo "      (browsers will warn on first visit — expected for self-signed;"
    echo "       pre-place your own cert at SSL_CERT_PATH/SSL_KEY_PATH to silence)"
  fi

  # docker-compose.yml bind-mounts `${SSL_CERT_PATH}` and `${SSL_KEY_PATH}`
  # verbatim as the HOST-side source paths. Relative paths in those env vars
  # resolve relative to the compose file (= ${SCRIPT_DIR}/manifests/), not
  # the install script. To keep the operator's UX ("just edit EXTERNAL_IP")
  # without making them think about compose-relative paths, also stage the
  # certs into manifests/ (compose file dir) and rewrite the .env vars to
  # point there. Absolute paths in the .env are left untouched.
  if [[ "${cert_file}" != /* ]]; then
    local staged_cert="${SCRIPT_DIR}/manifests/$(basename "${cert_file}")"
    local staged_key="${SCRIPT_DIR}/manifests/$(basename "${key_file}")"
    cp "${cert_file}" "${staged_cert}"
    cp "${key_file}" "${staged_key}"
    chmod 600 "${staged_key}"
    set_env_var "SSL_CERT_PATH" "${staged_cert}" "${ENV_FILE}"
    set_env_var "SSL_KEY_PATH"  "${staged_key}"  "${ENV_FILE}"
    SSL_CERT_PATH="${staged_cert}"
    SSL_KEY_PATH="${staged_key}"
    echo ">>> staged certs into manifests/ and updated SSL_CERT_PATH/SSL_KEY_PATH in .env"
  fi
}
ensure_tls_cert

# ---------- ALLOWED_ORIGINS auto-fill ----------
# The backend rejects /query from any Origin not in ALLOWED_ORIGINS (CSRF).
# install.sh auto-appends https://${EXTERNAL_IP} if missing, so the operator
# never hits a silent CORS failure on first browser access. The console
# image always serves HTTPS in this flavor, on the default 443 port (browsers
# strip the default port from Origin, so we don't include it).
ensure_allowed_origins() {
  local origin="https://${EXTERNAL_IP}"
  local current
  current="$(awk -F= '$1=="ALLOWED_ORIGINS" {sub(/^[^=]*=/, ""); print; exit}' "${ENV_FILE}" 2>/dev/null)"
  if [[ -z "${current// }" ]]; then
    echo ">>> ALLOWED_ORIGINS empty — setting to ${origin}"
    set_env_var "ALLOWED_ORIGINS" "${origin}" "${ENV_FILE}"
  elif [[ ",${current}," != *",${origin},"* ]]; then
    echo ">>> ALLOWED_ORIGINS missing ${origin} — appending"
    set_env_var "ALLOWED_ORIGINS" "${current},${origin}" "${ENV_FILE}"
  else
    echo ">>> ALLOWED_ORIGINS already includes ${origin}"
    return 0
  fi
  # Re-source so the auto-filled value is in our shell scope.
  set -a; . "${ENV_FILE}"; set +a
}
ensure_allowed_origins

# ---------- preflight ----------
echo ">>> preflight"
bash "${HELPERS_DIR}/preflight.sh" --flavor="${FLAVOR}"

# ---------- image acquisition ----------
if [[ ${SKIP_IMAGE_LOAD} -eq 0 ]]; then
  case "${MODE}" in
    tarball)
      : "${IMAGES_GZ:=${IMAGES_GZ_DEFAULT}}"
      [[ -f "${IMAGES_GZ}" ]] || {
        echo "ERROR: images bundle not found at ${IMAGES_GZ}" >&2
        echo "       extract agent-platform-images-<v>.tar.gz as a sibling, OR pass --images=<path>" >&2
        exit 1
      }
      # Optional SHA256 verification against manifest.yaml. The check is
      # skipped when the expected sha is empty (single-arch / no per-arch
      # binding), when the operator explicitly opts out via SKIP_SHA_CHECK=1,
      # OR when the IMAGES_GZ was overridden via --images= (per-arch bundle
      # path: the operator already picked the matching arch tarball; sha is
      # then verified by load-images.sh against SHA256SUMS next to the bundle).
      expected_sha="$(awk '/^  sha256:[[:space:]]*/ { sub(/^  sha256:[[:space:]]*/, ""); print; exit }' \
                        "${SCRIPT_DIR}/manifest.yaml" 2>/dev/null || true)"
      if [[ -n "${expected_sha}" && "${expected_sha}" != '""' && "${expected_sha}" != "<auto>" \
            && "${IMAGES_GZ_OVERRIDE:-0}" != "1" ]]; then
        actual_sha="$(sha256sum "${IMAGES_GZ}" | awk '{print $1}')"
        if [[ "${actual_sha}" != "${expected_sha}" ]]; then
          echo "ERROR: image bundle SHA256 mismatch" >&2
          echo "       expected: ${expected_sha}" >&2
          echo "       actual:   ${actual_sha}" >&2
          exit 1
        fi
      fi
      echo ">>> loading images from ${IMAGES_GZ}"
      bash "${HELPERS_DIR}/load-images.sh" "${IMAGES_GZ}"
      ;;
    source-tree)
      echo ">>> pulling images from registry"
      docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" \
        -p "${PROJECT_NAME}" pull
      ;;
  esac
fi

# ---------- render prometheus.yml from template ----------
# Render ${SCRIPT_DIR}/prometheus.yml.tmpl → ${SCRIPT_DIR}/manifests/prometheus.yml
# (compose file dir, so the bind-mount `./prometheus.yml` in docker-compose.yml
# resolves correctly). Substitute <LITELLM_API_KEY> with the same
# LITELLM_MASTER_KEY that gets injected into the litellm container (so
# prometheus's bearer token matches litellm's expectation and the litellm-proxy
# target reports UP). Re-renders on every install so a rotated key is picked
# up automatically. The rendered file is gitignored + mode 600.
PROM_TEMPLATE="${SCRIPT_DIR}/prometheus.yml.tmpl"
PROM_OUT="${SCRIPT_DIR}/manifests/prometheus.yml"
if [[ -f "${PROM_TEMPLATE}" ]]; then
  if [[ -z "${LITELLM_MASTER_KEY:-}" ]]; then
    echo "ERROR: LITELLM_MASTER_KEY is empty — cannot render prometheus.yml." >&2
    echo "       (ensure_secret should have generated one above; if not, set it in .env)" >&2
    exit 1
  fi
  sed "s|<LITELLM_API_KEY>|${LITELLM_MASTER_KEY}|g" "${PROM_TEMPLATE}" > "${PROM_OUT}"
  echo ">>> rendered prometheus.yml.tmpl → manifests/prometheus.yml (LITELLM_API_KEY substituted)"
else
  echo "ERROR: ${PROM_TEMPLATE} not found" >&2
  echo "       (Makefile should package prometheus.yml.tmpl alongside the tarball)" >&2
  exit 1
fi
chmod 600 "${PROM_OUT}"   # contains the master key

# ---------- apply ----------
# CONFIG_DIR: explicit export only in tarball mode (where the in-tarball
# config/ dir has the runtime configs). In source-tree mode we leave the
# compose file's default (../../common) to take effect.
if [[ -n "${CONFIG_DIR}" ]]; then
  export CONFIG_DIR
fi

echo ">>> starting stack (docker compose up -d)"
docker compose \
  -f "${COMPOSE_FILE}" \
  --env-file "${ENV_FILE}" \
  -p "${PROJECT_NAME}" \
  up -d

# ---------- smoke test ----------
echo ">>> verify"
# Tarball mode bundles verify.sh at the tarball root. Source-tree mode has it
# in the same dir too (canonical source-of-truth, same as install.sh).
# In either case it lives at $SCRIPT_DIR/verify.sh when present; fall back
# to the helpers dir if not.
if [[ -x "${SCRIPT_DIR}/verify.sh" ]]; then
  bash "${SCRIPT_DIR}/verify.sh" || echo ">>> one or more smoke checks failed; see 'docker compose logs' for details" >&2
elif [[ -x "${HELPERS_DIR}/verify.sh" ]]; then
  bash "${HELPERS_DIR}/verify.sh" || true
else
  echo ">>> verify.sh not found — skipping smoke test" >&2
fi

# ---------- banner ----------
BACKEND_PORT_VAL="${BACKEND_PORT:-8080}"
CONSOLE_PORT_VAL="${CONSOLE_PORT:-80}"
EXTERNAL_IP_VAL="${EXTERNAL_IP:-0.0.0.0}"

# If EXTERNAL_IP is 0.0.0.0 we can't tell which one the operator will use;
# try a few common candidates and pick the first non-loopback one.
if [[ "${EXTERNAL_IP_VAL}" == "0.0.0.0" ]]; then
  detected_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  if [[ -z "${detected_ip}" || "${detected_ip}" == "127.0.0.1" ]]; then
    detected_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '/src/{print $7; exit}')"
  fi
  BANNER_IP="${detected_ip:-<host-ip>}"
else
  BANNER_IP="${EXTERNAL_IP_VAL}"
fi

cat <<EOF

────────────────────────────────────────────────────────────
 agent-platform stack is up (mode=${MODE})

   Console (UI — externally exposed):  http://${BANNER_IP}:${CONSOLE_PORT_VAL}/
     (open in your browser; nginx proxies /query to the backend in-network)
     bind IP:    ${BIND_IP:-0.0.0.0}  (override via BIND_IP in .env; on macOS keep 0.0.0.0)

   Backend (control plane — loopback only):  http://localhost:${BACKEND_PORT_VAL}/
     GraphQL:                 http://localhost:${BACKEND_PORT_VAL}/query
     Playground:              http://localhost:${BACKEND_PORT_VAL}/
     admin user:              admin
     admin password:          ${ADMIN_BOOTSTRAP_PASSWORD}

   LiteLLM (data plane — loopback only):      http://localhost:4000
     master key:              $(awk -F= '$1=="LITELLM_MASTER_KEY"{print $2; exit}' .env)

   Prometheus (externally exposed):            http://${BANNER_IP}:9090/
     (bind IP follows BIND_IP; scrape :9090/metrics)

   Postgres (loopback only):                  localhost:5433  (user=${POSTGRES_USER:-agentplatform_user}, db=${POSTGRES_DB:-agentplatform})
   Redis    (loopback only):                  localhost:6379

   IMPORTANT: ALLOWED_ORIGINS in .env must include the URL you use to reach
              the console above — otherwise the backend will reject /query
              requests with a CORS error. Set it to:
              ALLOWED_ORIGINS=http://${BANNER_IP}:${CONSOLE_PORT_VAL},http://localhost:${CONSOLE_PORT_VAL}

 Console access — open in your browser:
   URL:               https://${BANNER_IP}:${CONSOLE_PORT_VAL}/
   Username:          admin@platform.local
   Password:          ${ADMIN_BOOTSTRAP_PASSWORD}
   (self-signed cert → browser will warn on first visit; click through,
    or pre-place your own cert at SSL_CERT_PATH/SSL_KEY_PATH to silence)

 Add an upstream from the UI (or GraphQL):
   model=openai/MiniMax-Text-01  api_base=https://api.minimaxi.com/v1  apiKey=<your minimax key>

 To stop / clean / uninstall:
   ./install.sh down     # stop containers, keep volumes
   ./install.sh clean    # stop containers + wipe volumes
   ./install.sh status   # show container state
   ./uninstall.sh        # alias for ./install.sh down (kept for compat)
   ./uninstall.sh --purge
────────────────────────────────────────────────────────────
EOF