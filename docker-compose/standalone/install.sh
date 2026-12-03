#!/usr/bin/env bash
# install.sh — install / manage the dc-standalone flavor.
#
# Layout: install.sh + verify.sh + uninstall.sh + manifest.yaml + .env.example
# + certs/ live at the flavor root. The compose file, init-db.sh, grafana/,
# the prometheus.yml template, the litellm config, the rendered prometheus.yml,
# the otel-collector template + env + rendered config, and the runtime
# shared-spans/ jsonl dir all live under manifests/ (alongside docker-compose.yml
# so compose's relative bind-mounts resolve cleanly with ./... paths). Helper
# scripts (symlinks → ../../common/scripts/) live in scripts/. The same
# layout applies to both the source tree checkout and the released tarball.
#
# Image acquisition (auto):
#   - if <flavor-root>/../agent-platform-images-<v>-<arch>/images/images.tar.gz
#     exists (tarball install extracts the matching-arch bundle as a sibling),
#     load + SHA256-verify it;
#   - otherwise pull directly from the registry (developer checkout).
# Force either path with --images=<file> or --skip-image-load.
#
# Marketplace agent packages (auto):
#   - the catalog + skill zips ship in a separate bundle
#     (agent-platform-marketplace-dist-<v>.tar.gz). install.sh looks for it
#     as a sibling of this flavor dir, and — in a source checkout — in the
#     repo's dist/ (the output of `make package-marketplace-dist`).
#     Force a path with --marketplace-dist=<dir> or MARKETPLACE_DIST_DIR=<dir>.
#
# Usage:
#   install.sh [up|down|status]
#              [--env-file=<path>] [--images=<path>] [--skip-image-load]
#              [--namespace=<name>] [--marketplace-dist=<dir>]
#
# Sub-actions (default = up):
#   up     bring the stack up (generates .env on first run if missing)
#   down   stop containers, keep volumes
#   status show container state
#
# For volume-wipe and full uninstall use ./uninstall.sh (no flag = wipe
# volumes; --purge = + images + generated configs).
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
MARKETPLACE_DIST_OVERRIDE=""
for arg in "$@"; do
  case "${arg}" in
    up|down|status) ACTION="${arg}" ;;
    clean)
      echo "ERROR: 'clean' is no longer an install.sh sub-action." >&2
      echo "       Use ./uninstall.sh        to stop containers + wipe named volumes (was: install.sh clean)" >&2
      echo "       Use ./uninstall.sh --purge to also remove images + generated configs (.env, certs/, prometheus.yml, ...)" >&2
      exit 2 ;;
    --skip-image-load)     SKIP_IMAGE_LOAD=1 ;;
    --env-file=*)          ENV_FILE="${arg#*=}" ;;
    --images=*)            IMAGES_GZ="${arg#*=}" ; IMAGES_GZ_OVERRIDE=1 ;;
    --marketplace-dist=*)  MARKETPLACE_DIST_OVERRIDE="${arg#*=}" ;;
    -h|--help)
      sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//' | tr -d '\r'
      exit 0 ;;
    *) echo "WARN: unknown arg ${arg}" ;;
  esac
done

# ---------- canonical paths ----------
# Same shape for source tree and tarball:
#   <flavor-root>/
#     install.sh, verify.sh, uninstall.sh, manifest.yaml, .env.example, certs/
#     manifests/   (docker-compose.yml, init-db.sh, grafana/,
#                   prometheus.yml.tmpl + rendered prometheus.yml,
#                   litellm-config.yaml, otel-collector/{config.template.yaml,
#                   env.example, rendered config.yaml + env}, shared-spans/)
#     scripts/     (symlinks → ../../common/scripts/{preflight,load-images,generate-secrets}.sh)
HELPERS_DIR="${SCRIPT_DIR}/scripts"
COMPOSE_FILE="${SCRIPT_DIR}/manifests/docker-compose.yml"
ENV_TEMPLATE="${SCRIPT_DIR}/.env.example"

# ---------- shared bundle locator ----------
# The single source of truth for "where is the sibling release bundle?".
# In the released tarball it ships next to this script (scripts/); in a
# source checkout it lives at the repo root (common/scripts/).
#
# NOTE: `source` of a missing file aborts the shell even when it is the
# left side of `||` (a failing special builtin), so the path is probed
# with a test first — never with the source's own exit status.
__lb_helper=""
for __lb_c in "${SCRIPT_DIR}/scripts/locate-bundle.sh" \
               "${SCRIPT_DIR}/../../common/scripts/locate-bundle.sh"; do
  if [[ -f "${__lb_c}" ]]; then __lb_helper="${__lb_c}"; break; fi
done
if [[ -z "${__lb_helper}" ]]; then
  echo "ERROR: locate-bundle.sh not found (looked in ${SCRIPT_DIR}/scripts/ and ${SCRIPT_DIR}/../../common/scripts/)" >&2
  exit 1
fi
# shellcheck source=/dev/null
. "${__lb_helper}"
unset __lb_c __lb_helper

# Repo root when running from a source checkout, empty in a tarball.
REPO_ROOT="$(bundle_repo_root "${SCRIPT_DIR}")"

# Resolve the per-arch offline image bundle the operator extracted as a
# sibling. The tarball creates `agent-platform-images-<v>-<arch>/` (see
# Makefile RELEASE_DIR_IMAGES_PREFIX); we glob for that and take the
# first match. An empty IMAGES_GZ_DEFAULT means no bundle found → fall
# through to the registry pull path below.
IMAGES_GZ_DEFAULT="$(locate_bundle "${SCRIPT_DIR}" agent-platform-images \
                       "images/images.tar.gz" || true)"

# ---------- down / status ----------
# These actions don't need an .env file (they just call `docker compose down`).
# Volume / image / config-file cleanup lives in ./uninstall.sh.
if [[ "${ACTION}" != "up" ]]; then
  : "${ENV_FILE:=${SCRIPT_DIR}/.env}"
  [[ -f "${ENV_FILE}" ]] && { set -a; . "${ENV_FILE}"; set +a; }
  case "${ACTION}" in
    down)
      docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" \
        -p "${PROJECT_NAME}" down
      echo "stack stopped (pg/redis/prom volumes kept)."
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
echo ">>> flavor=${FLAVOR}, env=${ENV_FILE}"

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
  for var in LITELLM_IMAGE BACKEND_IMAGE CONSOLE_IMAGE POSTGRES_IMAGE REDIS_IMAGE PROMETHEUS_IMAGE MARKETPLACE_IMAGE; do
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
    LITELLM_MASTER_KEY)         val="sk-local-$(openssl rand -base64 24 | tr -d '/+=' | head -c 24)" ;;
    # Cryptographic keys don't have a complexity policy (they're not user passwords).
    LITELLM_SALT_KEY)         val="$(openssl rand -hex 24)" ;;
    POSTGRES_PASSWORD)        val="$(openssl rand -hex 24)" ;;
    SECRETS_ENCRYPTION_KEY)   val="$(openssl rand -hex 32)" ;;
    # marketplace-api's Basic Auth password. Not a user password (no complexity
    # policy upstream) but it IS the credential the agent VMs log in with, so
    # keep it high-entropy.
    MARKETPLACE_API_PASSWORD) val="$(openssl rand -hex 24)" ;;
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
ensure_secret SECRETS_ENCRYPTION_KEY
ensure_secret MARKETPLACE_API_PASSWORD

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

# ---------- console ports ----------
# The console image serves TWO listeners and the flavor publishes both:
#
#   CONSOLE_HTTPS_PORT (default 443) — the HTTPS entry the operator uses.
#   CONSOLE_HTTP_PORT  (default 80)  — the plain-HTTP entry that 301-redirects
#                                       to the HTTPS one.
#
# CONSOLE_HTTPS_PORT has to be configurable: on Linux, binding 443 as a
# non-root user needs CAP_NET_BIND_SERVICE, so an appliance install without
# that capability moves the console to e.g. 8443.
#
# Older .env files carry a bare `CONSOLE_PORT=80`. Back then that variable
# named the plain-HTTP listener's host port and was NEVER honoured (the
# compose hardcoded both ports), so the value has always meant "80" in
# practice. Map it onto CONSOLE_HTTP_PORT and keep it working — dropping it
# silently would move the console's HTTP entry and break the redirect for
# anyone who had actually changed it.
normalize_console_ports() {
  local legacy
  legacy="$(awk -F= '$1=="CONSOLE_PORT" {sub(/^[^=]*=/, ""); print; exit}' "${ENV_FILE}" 2>/dev/null)"
  if [[ -n "${legacy// }" ]] && ! grep -qE "^CONSOLE_HTTP_PORT=" "${ENV_FILE}"; then
    echo ">>> CONSOLE_PORT=${legacy} is the legacy name for the console's plain-HTTP port —"
    echo "    migrating it to CONSOLE_HTTP_PORT=${legacy} (CONSOLE_HTTPS_PORT now controls the HTTPS entry)"
    set_env_var "CONSOLE_HTTP_PORT" "${legacy}" "${ENV_FILE}"
  fi
}
normalize_console_ports
ensure_default CONSOLE_HTTPS_PORT 443
ensure_default CONSOLE_HTTP_PORT  80
# Re-source so the (possibly just-written) values are in scope for the
# ALLOWED_ORIGINS computation further down.
set -a; . "${ENV_FILE}"; set +a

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
# install.sh auto-appends the console's origin if missing, so the operator
# never hits a silent CORS failure on first browser access.
#
# The console image always serves HTTPS in this flavor. A browser's Origin
# header carries the port ONLY when it isn't the scheme's default — so the
# origin is `https://<ip>` for the default 443 and `https://<ip>:<port>` for
# a moved console. Getting this wrong makes every GraphQL call fail with a
# CORS error while the SPA itself loads fine, which is a confusing symptom.
ensure_allowed_origins() {
  local origin="https://${EXTERNAL_IP}"
  if [[ "${CONSOLE_HTTPS_PORT:-443}" != "443" ]]; then
    origin="https://${EXTERNAL_IP}:${CONSOLE_HTTPS_PORT}"
  fi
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

# ---------- MARKETPLACE_API_BASE_URL auto-fill ----------
# This address is used for TWO things:
#   1. the backend container syncs the agent catalog / skill index / package
#      config schemas from it, and proxies skill upload+download through it;
#   2. the backend stamps it verbatim into the agent VM's guestinfo
#      (agentmgr.agent_marketplace_url), which the OVA's firstboot script
#      passes to `agentpkg login --server $URL` — so the VM installs its agent
#      packages from here too.
# Because of (2) it must be an address the agent VMs can reach, NOT a compose
# service name. Default: https://${EXTERNAL_IP}:${MARKETPLACE_PORT}. Operators
# with a DNS name / CA-signed cert should set it explicitly in .env.
ensure_marketplace_base_url() {
  local current
  current="$(awk -F= '$1=="MARKETPLACE_API_BASE_URL" {sub(/^[^=]*=/, ""); print; exit}' "${ENV_FILE}" 2>/dev/null)"
  if [[ -z "${current// }" ]]; then
    local url="https://${EXTERNAL_IP}:${MARKETPLACE_PORT:-8443}"
    echo ">>> MARKETPLACE_API_BASE_URL empty — setting to ${url}"
    echo "    (must be reachable from the agent VMs too — they run 'agentpkg login --server ${url}')"
    set_env_var "MARKETPLACE_API_BASE_URL" "${url}" "${ENV_FILE}"
  else
    echo ">>> MARKETPLACE_API_BASE_URL already set to ${current} — keeping"
  fi
  # Re-source so the auto-filled value is in our shell scope.
  set -a; . "${ENV_FILE}"; set +a
}
ensure_marketplace_base_url

# ---------- preflight ----------
echo ">>> preflight"
bash "${HELPERS_DIR}/preflight.sh" --flavor="${FLAVOR}"

# ---------- image acquisition ----------
# Auto: load the local images bundle if one is found at the default path
# (tarball install extracts it as a sibling); otherwise pull from the
# configured registry (developer checkout, no offline bundle). Operators can
# force either path with --images=<file> or --skip-image-load.
if [[ ${SKIP_IMAGE_LOAD} -eq 0 ]]; then
  : "${IMAGES_GZ:=${IMAGES_GZ_DEFAULT}}"
  if [[ -n "${IMAGES_GZ}" && -f "${IMAGES_GZ}" ]]; then
    # SHA256 verification. Prefer the image bundle's own SHA256SUMS file
    # (always shipped next to images.tar.gz by build-images.sh — canonical,
    # stays in sync with any rebuild). Fall back to the install flavor's
    # manifest.yaml `images.sha256:` field for legacy / no-bundle setups.
    # Skipped when --images= was passed (operator picked the bundle; load-images.sh
    # re-verifies SHA256SUMS at load time).
    expected_sha=""
    BUNDLE_DIR="$(dirname "${IMAGES_GZ}")"   # .../agent-platform-images-<v>-<arch>/images/
    if [[ -f "${BUNDLE_DIR}/SHA256SUMS" ]]; then
      expected_sha="$(awk '{print $1}' "${BUNDLE_DIR}/SHA256SUMS" | head -1)"
    else
      expected_sha="$(awk '/^  sha256:[[:space:]]*/ { sub(/^  sha256:[[:space:]]*/, ""); sub(/[[:space:]]*#.*$/, ""); print; exit }' \
                        "${SCRIPT_DIR}/manifest.yaml" 2>/dev/null || true)"
    fi
    if [[ -n "${expected_sha}" && "${IMAGES_GZ_OVERRIDE:-0}" != "1" ]]; then
      actual_sha="$(sha256sum "${IMAGES_GZ}" | awk '{print $1}')"
      if [[ "${actual_sha}" != "${expected_sha}" ]]; then
        echo "ERROR: image bundle SHA256 mismatch" >&2
        echo "       expected: ${expected_sha}" >&2
        echo "       actual:   ${actual_sha}" >&2
        echo "       bundle:   ${IMAGES_GZ}" >&2
        exit 1
      fi
    fi
    echo ">>> loading images from ${IMAGES_GZ}"
    bash "${HELPERS_DIR}/load-images.sh" "${IMAGES_GZ}"
  else
    echo ">>> no local images bundle — pulling from registry"
    docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" \
      -p "${PROJECT_NAME}" pull
  fi
fi

# ---------- marketplace dist/ 落位 ----------
# marketplace-api 启动时必须能读到 dist/index.json，否则进程直接 exit 1
# (LoadIndex 失败即退出)；index.json 引用的每个 tarball 也必须在 dist/ 里
# 且 sha256 匹配，否则同样启动失败。两种来源：
#
#   1) 完整 dist 包 —— 运维把 agent-platform-marketplace-dist-<v>.tar.gz
#      解到 flavor 根目录的旁边（和离线镜像包一样的用法），里面是
#      agent-marketplace-packages 仓库产出的 dist/。
#   2) 空种子 —— 发布包内 manifests/marketplace/seed/，catalog 为空但
#      服务能起来（"智能体市场"页会是空的）。
#
# 两条路径的落点都是 manifests/marketplace/dist —— compose 的 bind-mount
# 源（相对 compose 文件解析，所以必须是 manifests/ 下面）。
MARKETPLACE_DIR="${SCRIPT_DIR}/manifests/marketplace"
MARKETPLACE_DIST="${MARKETPLACE_DIR}/dist"
MARKETPLACE_SEEDS="${MARKETPLACE_DIR}/seed"

# Accept either the dist dir itself (the one holding index.json) or the
# bundle dir that contains it — operators reach for both. Echo the dist dir;
# fail if neither has an index.json.
resolve_marketplace_dist() {
  local p="$1"
  if [[ -f "${p}/index.json" ]]; then
    printf '%s\n' "${p}"
  elif [[ -f "${p}/dist/index.json" ]]; then
    printf '%s\n' "${p}/dist"
  else
    return 1
  fi
}

# Probe for the independent dist bundle. Resolution order (first hit wins):
#
#   1) --marketplace-dist=<dir>       — explicit, highest priority
#   2) $MARKETPLACE_DIST_DIR           — from .env or the shell environment
#   3) <flavor-root>/../agent-platform-marketplace-dist-*/dist
#                                    — the release layout: the operator
#      extracts the bundle as a sibling of the flavor dir on the target host
#   4) <repo-root>/agent-platform-marketplace-dist-*/dist
#   5) <repo-root>/dist/agent-platform-marketplace-dist-*/dist
#                                    — source-checkout only: the bundle
#      extracted at the repo root, or the build output of
#      `make package-marketplace-dist` (which lands in dist/)
#
# 3 is probed before 4/5 so the release layout keeps its exact behaviour.
# 4/5 only apply in a source checkout — the marker is the repo's
# common/scripts/ dir, which only exists there (the released tarball ships
# real script files, and its parent dirs are the operator's own).
MARKETPLACE_DIST_PKG=""
if [[ -n "${MARKETPLACE_DIST_OVERRIDE:-}" ]]; then
  if ! MARKETPLACE_DIST_PKG="$(resolve_marketplace_dist "${MARKETPLACE_DIST_OVERRIDE}")"; then
    echo "ERROR: --marketplace-dist=${MARKETPLACE_DIST_OVERRIDE} has no index.json" >&2
    echo "       point it at the dist dir (…/agent-platform-marketplace-dist-<v>/dist)" >&2
    exit 1
  fi
  echo ">>> marketplace dist (--marketplace-dist): ${MARKETPLACE_DIST_PKG}"
elif [[ -n "${MARKETPLACE_DIST_DIR:-}" ]]; then
  if ! MARKETPLACE_DIST_PKG="$(resolve_marketplace_dist "${MARKETPLACE_DIST_DIR}")"; then
    echo "ERROR: MARKETPLACE_DIST_DIR=${MARKETPLACE_DIST_DIR} has no index.json" >&2
    echo "       point it at the dist dir (…/agent-platform-marketplace-dist-<v>/dist)" >&2
    exit 1
  fi
  echo ">>> marketplace dist (MARKETPLACE_DIST_DIR): ${MARKETPLACE_DIST_PKG}"
else
  MARKETPLACE_DIST_PKG="$(locate_bundle "${SCRIPT_DIR}" agent-platform-marketplace-dist \
                           "dist" "${REPO_ROOT}" "index.json" || true)"
fi

# 清空 dist/ 的**内容**，而不是删掉目录本身。
#
# dist/ 是 compose 的 bind-mount 源（./marketplace/dist → 容器内
# /var/lib/agent-marketplace/dist）。`rm -rf` + `mkdir` 换掉目录 inode 后，
# 已经在跑的 marketplace-api 容器仍然持着旧 inode 的挂载 —— 容器里
# index.json 直接消失，API 每 10 秒的热加载全部失败
# （"reload failed, keeping old agents index ... no such file or
# directory"），而 install.sh 看到的宿主目录却是好的。保留目录 inode
# 就不会打断已有容器的挂载。
if [[ -d "${MARKETPLACE_DIST}" ]]; then
  find "${MARKETPLACE_DIST}" -mindepth 1 -delete 2>/dev/null || true
fi
mkdir -p "${MARKETPLACE_DIST}/skills"
if [[ -n "${MARKETPLACE_DIST_PKG}" && -f "${MARKETPLACE_DIST_PKG}/index.json" ]]; then
  echo ">>> using marketplace dist bundle: ${MARKETPLACE_DIST_PKG}"
  cp -R "${MARKETPLACE_DIST_PKG}/." "${MARKETPLACE_DIST}/"
  # The skills dir is the upload target (console「技能管理」页 writes into it)
  # and the bundle ships it read-only — make it writable for the container.
  chmod -R u+w "${MARKETPLACE_DIST}/skills" 2>/dev/null || true
  # The tarballs ship 0600 (built by the packaging side). The marketplace-api
  # container reads them through a read-only bind-mount, so they only need to
  # be *readable* — 0644 keeps the container working regardless of which uid
  # it runs as, and they're not secrets (the sha256 sidecar is the integrity
  # check).
  find "${MARKETPLACE_DIST}" -type f ! -path '*/skills/*' -exec chmod 644 {} + 2>/dev/null || true
else
  echo ">>> no marketplace dist bundle found — seeding an empty catalog"
  echo "    (the '智能体市场' page will be empty; get the agent packages with"
  echo "     one of:"
  echo "       - extract agent-platform-marketplace-dist-<v>.tar.gz next to this directory"
  echo "       - in a source checkout: 'make package-marketplace-dist' (the repo's dist/ is picked up)"
  echo "       - pass --marketplace-dist=<dir> (or set MARKETPLACE_DIST_DIR in .env)"
  echo "     then re-run ./install.sh up)"
  cp -R "${MARKETPLACE_SEEDS}/." "${MARKETPLACE_DIST}/"
fi
chmod 644 "${MARKETPLACE_DIST}/index.json" 2>/dev/null || true

# ---------- marketplace skills 仓库落位 ----------
# marketplace-api 的 skills_dir 是一个**扁平**目录（见 agent-marketplace-packages
# internal/repo/dir.go）：
#
#     <skills_dir>/skills-index.json          ← 索引
#     <skills_dir>/<name>-<src>-<ver>.zip     ← 技能包
#     <skills_dir>/<name>-<src>-<ver>.zip.sha256
#
# 而 dist 包里的布局是 `dist/skills-index.json` + `dist/skills/*.zip` —— 索引和
# zips **不在同一个目录**，API 按 skills_dir 去找就什么都找不到（skills=0）。
# 所以要把它们展平后放进 compose 挂载的那个可写目录
# (manifests/marketplace/skills/)。
#
# 索引与 zip 分开处理：
#
#   * 索引 —— 只在**不存在**时铺。skills 目录同时是 console 上传技能后的落点，
#     上传会让 marketplace-api 把新技能合并进这里的 skills-index.json；
#     重复 install 用 bundle 的索引盖回去会把运维上传的技能从目录里抹掉。
#
#   * zip —— **总是补齐**（已存在的不动）。索引引用的 zip 少一个，
#     marketplace-api 的热加载就整片失败（"reload skills index: validate
#     failed, keeping old"），技能目录静默变空 —— 而宿主目录看着是好的。
#     只靠"索引在不在"来判断铺没铺过，会漏掉这种坏状态。
MARKETPLACE_SKILLS="${MARKETPLACE_DIR}/skills"
mkdir -p "${MARKETPLACE_SKILLS}"
if [[ -f "${MARKETPLACE_DIST}/skills-index.json" && -d "${MARKETPLACE_DIST}/skills" ]]; then
  if [[ ! -f "${MARKETPLACE_SKILLS}/skills-index.json" ]]; then
    cp "${MARKETPLACE_DIST}/skills-index.json" "${MARKETPLACE_SKILLS}/"
    echo ">>> marketplace skills index staged from the dist bundle"
  fi
  # zips + sha256 sidecars（索引按裸文件名引用，所以是扁平拷贝）
  staged=0
  while IFS= read -r f; do
    b="$(basename "${f}")"
    [[ -f "${MARKETPLACE_SKILLS}/${b}" ]] && continue
    cp "${f}" "${MARKETPLACE_SKILLS}/"
    staged=$((staged + 1))
  done < <(find "${MARKETPLACE_DIST}/skills" -maxdepth 1 -type f \
             \( -name '*.zip' -o -name '*.zip.sha256' \) | sort)
  chmod 644 "${MARKETPLACE_SKILLS}"/* 2>/dev/null || true
  total="$(find "${MARKETPLACE_SKILLS}" -maxdepth 1 -name '*.zip' | wc -l | tr -d ' ')"
  if (( staged > 0 )); then
    echo ">>> marketplace skills staged: ${staged} file(s) added, ${total} skill zip(s) total"
  else
    echo ">>> marketplace skills already complete (${total} skill zip(s))"
  fi
fi

# backend 的 logo 缓存目录 —— 容器内 root 写、宿主可读。
mkdir -p "${MARKETPLACE_DIR}/backend-data/logos"
chmod 755 "${MARKETPLACE_DIR}/backend-data" "${MARKETPLACE_DIR}/backend-data/logos" 2>/dev/null || true

# ---------- render prometheus.yml from template ----------
# Render ${SCRIPT_DIR}/manifests/prometheus.yml.tmpl → ${SCRIPT_DIR}/manifests/prometheus.yml
# (both files in the compose file's dir, so the bind-mount `./prometheus.yml`
# in docker-compose.yml resolves correctly). Substitute <LITELLM_API_KEY> with
# the same LITELLM_MASTER_KEY that gets injected into the litellm container (so
# prometheus's bearer token matches litellm's expectation and the litellm-proxy
# target reports UP). Re-renders on every install so a rotated key is picked
# up automatically. The rendered file is gitignored + world-readable (see
# chmod 644 below — the prometheus container runs as UID 65534 / nobody).
PROM_TEMPLATE="${SCRIPT_DIR}/manifests/prometheus.yml.tmpl"
PROM_OUT="${SCRIPT_DIR}/manifests/prometheus.yml"
PROM_CHANGED=0
if [[ -f "${PROM_TEMPLATE}" ]]; then
  if [[ -z "${LITELLM_MASTER_KEY:-}" ]]; then
    echo "ERROR: LITELLM_MASTER_KEY is empty — cannot render prometheus.yml." >&2
    echo "       (ensure_secret should have generated one above; if not, set it in .env)" >&2
    exit 1
  fi
  # Render to a temp file and compare, so an unchanged render doesn't cause a
  # needless prometheus reload.
  prom_tmp="$(mktemp "${SCRIPT_DIR}/manifests/.prometheus.yml.XXXXXX")"
  chmod 644 "${prom_tmp}"
  sed "s|<LITELLM_API_KEY>|${LITELLM_MASTER_KEY}|g" "${PROM_TEMPLATE}" > "${prom_tmp}"
  if [[ -f "${PROM_OUT}" ]] && cmp -s "${prom_tmp}" "${PROM_OUT}"; then
    rm -f "${prom_tmp}"
    echo ">>> prometheus.yml unchanged — leaving the running configuration alone"
  else
    # Write IN PLACE (truncate + rewrite, keeping the inode). The container
    # bind-mounts this exact file; replacing it (mv / a new inode) would leave
    # the container bound to the old file and it would never see the new one.
    cat "${prom_tmp}" > "${PROM_OUT}"
    rm -f "${prom_tmp}"
    PROM_CHANGED=1
    echo ">>> rendered prometheus.yml.tmpl → manifests/prometheus.yml (LITELLM_API_KEY substituted)"
  fi
else
  echo "ERROR: ${PROM_TEMPLATE} not found" >&2
  echo "       (Makefile should package prometheus.yml.tmpl alongside the tarball)" >&2
  exit 1
fi
chmod 644 "${PROM_OUT}"   # must be world-readable: the prometheus container runs
                           # as UID 65534 (nobody), and bind-mounts preserve the
                           # host file's mode. mode 600 owned by root would EACCES.
                           # The LITELLM_API_KEY bearer token here is the same
                           # value already in .env (mode 600 but readable by sudo),
                           # so the extra read exposure is marginal.

# ---------- render otel-collector config from template ----------
# Same algorithm as backend's deploy/start_litellm_and_db.sh:
#   1) Create otel-collector/env from env.example if missing
#   2) Build a sed script from every OTEL_*=value line in env (skip
#      comments / blanks / non-OTEL keys)
#   3) Pass 1: substitute ${OTEL_KEY} → value from env
#      Pass 2: collapse any remaining ${VAR:-default} → default
#      (handles keys whose env value is left commented — the template's
#       built-in default takes over)
#   4) Write manifests/otel-collector/config.yaml; compose bind-mounts
#      it as /etc/otelcol/config.yaml:ro.
# Re-renders on every install.sh up so a tuned value in env is picked
# up automatically (operator still has to restart the otel-collector
# container — install.sh up does that since the config is bind-mounted
# read-only and the collector doesn't watch for changes).
OTEL_DIR="${SCRIPT_DIR}/manifests/otel-collector"
if [[ -f "${OTEL_DIR}/config.template.yaml" ]]; then
  if [[ ! -f "${OTEL_DIR}/env" ]]; then
    echo ">>> creating ${OTEL_DIR}/env from env.example (defaults only — edit to override)"
    cp "${OTEL_DIR}/env.example" "${OTEL_DIR}/env"
  fi
  # Build a sed script: for each OTEL_*=value line in env, replace
  # ${KEY} with the value. Append an extra newline to guard against
  # env files that omit the trailing one (POSIX says they should, but
  # being defensive costs one extra line; `read` otherwise silently
  # drops the last unterminated line).
  TMP_SED="$(mktemp -t otel-render.XXXXXX)"
  trap 'rm -f "${TMP_SED}"' EXIT
  : > "${TMP_SED}"
  OVERRIDE_COUNT=0
  while IFS='=' read -r key val; do
    key="${key#"${key%%[![:space:]]*}"}"
    [[ -z "${key}" || "${key}" == \#* ]] && continue
    [[ "${key}" =~ ^OTEL_[A-Z0-9_]+$ ]] || continue
    printf 's|${%s}|%s|g\n' "${key}" "${val}" >> "${TMP_SED}"
    OVERRIDE_COUNT=$((OVERRIDE_COUNT + 1))
  done < <(cat "${OTEL_DIR}/env"; printf '\n')
  echo ">>> rendering ${OTEL_DIR}/config.yaml from template (overrides=${OVERRIDE_COUNT})"
  sed -f "${TMP_SED}" "${OTEL_DIR}/config.template.yaml" \
    | sed -E 's|\$\{[A-Z_][A-Z0-9_]*:-([^}]*)\}|\1|g' \
    > "${OTEL_DIR}/config.yaml"
  chmod 644 "${OTEL_DIR}/config.yaml"   # otel-collector reads it; harmless to be world-readable
  rm -f "${TMP_SED}"
  trap - EXIT
else
  echo "ERROR: ${OTEL_DIR}/config.template.yaml not found" >&2
  echo "       (Makefile should package it alongside the tarball)" >&2
  exit 1
fi

# ---------- ensure shared-spans/ runtime dir ----------
# Bind-mounted into the otel-collector (write) and the backend (read) at
# /shared. install.sh creates it on first run so compose up doesn't fail
# with a missing-host-dir error on a fresh checkout.
mkdir -p "${SCRIPT_DIR}/manifests/shared-spans"
chmod 755 "${SCRIPT_DIR}/manifests/shared-spans"

# ---------- reconcile the postgres identity with .env ----------
# The postgres image applies POSTGRES_USER / POSTGRES_PASSWORD / POSTGRES_DB
# ONLY while it initialises PGDATA — i.e. on the very first boot of the
# volume. The entrypoint reads them in docker_init_database_dir and ignores
# them on every later boot, so the live database keeps the identity it was
# created with while .env keeps whatever the operator last edited.
#
# The apps build DATABASE_URL from the *current* .env, so the drift shows up
# as "password authentication failed" / Prisma P1000 and the stack comes up
# half-dead. The usual advice — "re-create the volume" — throws away every
# row of real data to fix a credential.
#
# This makes .env authoritative: the live database is aligned to it. We can do
# that without knowing the CURRENT password, because the image's pg_hba.conf
# keeps `local all all trust` and `host all all 127.0.0.1/32 trust` — a
# connection from inside the container over the loopback interface is
# accepted without credentials.
#
# We deliberately connect over TCP (-h 127.0.0.1) instead of the unix
# socket: during the first-boot init phase the entrypoint runs a temporary
# server with `listen_addresses=''` (socket only), so a TCP connection is
# what tells us the real server is up and the volume is initialised.
compose() { docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" -p "${PROJECT_NAME}" "$@"; }

reconcile_postgres_identity() {
  local pg_user="${POSTGRES_USER:-agentplatform_user}"
  local pg_pass="${POSTGRES_PASSWORD:-}"
  local pg_db="${POSTGRES_DB:-agentplatform}"

  if [[ -z "${pg_pass}" ]]; then
    echo ">>> POSTGRES_PASSWORD is empty — skipping the database identity reconcile"
    return 0
  fi
  # The role and the database name end up in SQL as quoted identifiers; keep
  # them to the characters postgres allows for an unquoted name.
  if [[ ! "${pg_user}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] \
     || [[ ! "${pg_db}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    echo ">>> POSTGRES_USER/POSTGRES_DB are not valid postgres identifiers — skipping the reconcile" >&2
    return 0
  fi

  # Wait for the final server. TCP opens only after the init phase finished.
  local ready=0
  for _ in $(seq 1 60); do
    if compose exec -T postgres pg_isready -h 127.0.0.1 -U "${pg_user}" -d postgres >/dev/null 2>&1; then
      ready=1; break
    fi
    sleep 2
  done
  if (( ready == 0 )); then
    echo ">>> postgres did not open 127.0.0.1:5432 within 120s — skipping the database identity reconcile" >&2
    return 0
  fi

  # Find a role we can connect as. The .env user is the natural candidate;
  # if the operator renamed it, fall back to the bootstrap superuser names.
  local connect_as="" candidate
  for candidate in "${pg_user}" postgres agentplatform_user; do
    if compose exec -T postgres psql -h 127.0.0.1 -U "${candidate}" -d postgres -Atc "select 1" >/dev/null 2>&1; then
      connect_as="${candidate}"
      break
    fi
  done
  if [[ -z "${connect_as}" ]]; then
    echo ">>> ERROR: cannot reach postgres as any known role — the database identity is unknown." >&2
    echo "       Restore the original POSTGRES_USER in .env, or re-create the volume" >&2
    echo "       (docker compose down -v) to start from an empty database." >&2
    return 0
  fi

  # Does the .env role already exist?
  local role_exists
  role_exists="$(compose exec -T postgres psql -h 127.0.0.1 -U "${connect_as}" -d postgres -Atc \
      "select 1 from pg_roles where rolname = '${pg_user}'" 2>/dev/null | tr -d '[:space:]')"

  # Apply the identity. The password goes into a mode-600 temp file rather
  # than onto a command line, so it never shows up in the process list. A
  # single quote is escaped by doubling it (standard_conforming_strings = on,
  # the postgres default; the SET makes that explicit).
  local sql_file pw_literal
  sql_file="$(mktemp -t pg-identity.XXXXXX)"
  chmod 600 "${sql_file}"
  pw_literal="${pg_pass//\'/\'\'}"
  {
    printf 'SET standard_conforming_strings = on;\n'
    if [[ "${role_exists}" == "1" ]]; then
      printf 'ALTER ROLE "%s" WITH LOGIN SUPERUSER PASSWORD %s;\n' "${pg_user}" "'${pw_literal}'"
    else
      printf 'CREATE ROLE "%s" WITH LOGIN SUPERUSER PASSWORD %s;\n' "${pg_user}" "'${pw_literal}'"
    fi
  } > "${sql_file}"
  if compose exec -T postgres psql -h 127.0.0.1 -U "${connect_as}" -d postgres \
       -v ON_ERROR_STOP=1 < "${sql_file}" >/dev/null 2>&1; then
    if [[ "${role_exists}" == "1" ]]; then
      echo ">>> postgres: password for role '${pg_user}' aligned with .env"
    else
      echo ">>> postgres: created role '${pg_user}' from .env"
    fi
  else
    echo ">>> WARNING: could not align the postgres role with .env" >&2
  fi
  rm -f "${sql_file}"

  # The database itself is created by the entrypoint at init time only —
  # create it if the operator renamed POSTGRES_DB.
  if ! compose exec -T postgres psql -h 127.0.0.1 -U "${connect_as}" -d postgres -Atc \
       "select 1 from pg_database where datname = '${pg_db}'" 2>/dev/null | grep -q 1; then
    if compose exec -T postgres psql -h 127.0.0.1 -U "${connect_as}" -d postgres \
         -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"${pg_db}\"" >/dev/null 2>&1; then
      echo ">>> postgres: created database '${pg_db}'"
    else
      echo ">>> WARNING: could not create database '${pg_db}'" >&2
    fi
  fi
}

# ---------- apply ----------
# Phase 1 — the database first. It has to be up (and past its init phase)
# before we can align its identity with .env, and the applications must not
# start before that: they build DATABASE_URL from .env and would fail their
# very first connection, coming up half-dead.
echo ">>> starting the database (docker compose up -d postgres)"
compose up -d postgres

reconcile_postgres_identity

# Phase 2 — everything else. The compose file uses only `./...` bind-mount
# paths relative to its own dir (= ${SCRIPT_DIR}/manifests/), so no per-flavor
# env vars need to be exported for the operator.
echo ">>> starting stack (docker compose up -d)"
compose up -d

# ---------- tell prometheus to pick up its new config ----------
# Prometheus reloads its configuration on SIGHUP. It also watches the file
# with fsnotify and reloads on change — but inotify does NOT reliably
# propagate through a bind mount (macOS/OrbStack, Docker Desktop's file
# sharing, some network filesystems), and then the running prometheus keeps
# the OLD bearer token while litellm has already moved to the new one. The
# symptom is a silent one: prometheus reports the litellm target DOWN with
# "401 Unauthorized" while litellm itself is perfectly healthy.
#
# Signal it explicitly rather than trusting the watcher.
if [[ "${PROM_CHANGED}" -eq 1 ]]; then
  if compose ps -q litellm-prometheus 2>/dev/null | grep -q .; then
    echo ">>> reloading prometheus (config changed)"
    compose kill -s HUP litellm-prometheus >/dev/null 2>&1 || true
  fi
fi

# ---------- wait for the backend ----------
# The backend runs its ent migrations on first boot, so on a fresh volume it
# needs ~30-60s before it serves traffic. verify.sh probes that endpoint, and
# the smoke test would otherwise report a false failure on every cold
# install. Poll until it answers, with a bounded budget — a genuinely broken
# backend must still fall through to verify.sh's own error reporting.
#
# Wait for /healthz/ready, not /healthz: the readiness probe actually
# queries the database and redis, so it is the one that reflects a backend
# which is up but cannot reach its dependencies. That matters right after a
# database-credential rotation — the backend's connection pool has to
# re-authenticate, and /healthz would call that "healthy" while the API is
# still failing every query.
echo ">>> waiting for the backend to become ready"
backend_ready=0
for _ in $(seq 1 60); do
  if curl -fsS -o /dev/null --max-time 2 "http://127.0.0.1:${BACKEND_PORT:-8080}/healthz/ready" 2>/dev/null; then
    backend_ready=1
    break
  fi
  sleep 2
done
if (( backend_ready == 1 )); then
  echo ">>> backend is ready"
else
  echo ">>> backend did not become ready within 120s — the smoke test below will report it" >&2
fi

# ---------- smoke test ----------
echo ">>> verify"
# verify.sh lives at the flavor root in both source tree and tarball.
if [[ -x "${SCRIPT_DIR}/verify.sh" ]]; then
  bash "${SCRIPT_DIR}/verify.sh" || echo ">>> one or more smoke checks failed; see 'docker compose logs' for details" >&2
else
  echo ">>> verify.sh not found — skipping smoke test" >&2
fi

# ---------- banner ----------
BACKEND_PORT_VAL="${BACKEND_PORT:-8080}"
CONSOLE_HTTPS_PORT_VAL="${CONSOLE_HTTPS_PORT:-443}"
CONSOLE_HTTP_PORT_VAL="${CONSOLE_HTTP_PORT:-80}"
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

# A browser's Origin omits the port when it's the scheme default, and so
# should the URL we print — https://1.2.3.4/ and https://1.2.3.4:443/ are
# the same origin, but only the first form matches what the browser sends.
if [[ "${CONSOLE_HTTPS_PORT_VAL}" == "443" ]]; then
  CONSOLE_URL="https://${BANNER_IP}/"
else
  CONSOLE_URL="https://${BANNER_IP}:${CONSOLE_HTTPS_PORT_VAL}/"
fi

cat <<EOF

────────────────────────────────────────────────────────────
 agent-platform stack is up

   Console (UI — externally exposed):  ${CONSOLE_URL}
     (open in your browser; nginx proxies /query to the backend in-network)
     bind IP:    ${BIND_IP:-0.0.0.0}  (override via BIND_IP in .env; on macOS keep 0.0.0.0)
     http entry: http://${BANNER_IP}:${CONSOLE_HTTP_PORT_VAL}/  (301 → the https URL above)

   Backend (control plane — loopback only):  http://localhost:${BACKEND_PORT_VAL}/
     GraphQL:                 http://localhost:${BACKEND_PORT_VAL}/query
     Playground:              http://localhost:${BACKEND_PORT_VAL}/
     admin user:              admin
     admin password:          ${ADMIN_BOOTSTRAP_PASSWORD}

   LiteLLM (data plane — loopback only):      http://localhost:4000
     master key:              $(awk -F= '$1=="LITELLM_MASTER_KEY"{print $2; exit}' .env)

   Marketplace (agent packages — externally exposed):  https://${BANNER_IP}:${MARKETPLACE_PORT:-8443}/
     base URL:        ${MARKETPLACE_API_BASE_URL}
     password:        $(awk -F= '$1=="MARKETPLACE_API_PASSWORD"{print $2; exit}' .env)
     (the backend syncs the agent catalog here; agent VMs run
      'agentpkg login --server ${MARKETPLACE_API_BASE_URL}' to install agents)

   Prometheus (externally exposed):            http://${BANNER_IP}:9090/
     (bind IP follows BIND_IP; scrape :9090/metrics)

   OTel collector (loopback only):            http://localhost:4318 (OTLP/HTTP), :4317 (gRPC)
     shared jsonl:   ${SCRIPT_DIR}/manifests/shared-spans/requestlog-spans.jsonl
     Backend's requestlog file_ingest worker reads this same path
     (REQUESTLOG_SHARED_DIR=/shared). To tune batch/rotation knobs,
     edit manifests/otel-collector/env and re-run ./install.sh up.

   Postgres (loopback only):                  localhost:5433  (user=${POSTGRES_USER:-agentplatform_user}, db=${POSTGRES_DB:-agentplatform})
   Redis    (loopback only):                  localhost:6379

   IMPORTANT: ALLOWED_ORIGINS in .env must include the URL you use to reach
              the console above — otherwise the backend will reject /query
              requests with a CORS error. Set it to:
              ALLOWED_ORIGINS=${CONSOLE_URL}

 Console access — open in your browser:
   URL:               ${CONSOLE_URL}
   Username:          admin@platform.local
   Password:          ${ADMIN_BOOTSTRAP_PASSWORD}
   (self-signed cert → browser will warn on first visit; click through,
    or pre-place your own cert at SSL_CERT_PATH/SSL_KEY_PATH to silence)

 Add an upstream from the UI (or GraphQL):
   model=openai/MiniMax-Text-01  api_base=https://api.minimaxi.com/v1  apiKey=<your minimax key>

 To stop / uninstall:
   ./install.sh down     # stop containers, keep volumes
   ./install.sh status   # show container state
   ./uninstall.sh        # stop containers + WIPE named volumes (was: ./install.sh clean)
   ./uninstall.sh --purge   # + remove compose images (from docker cache) + delete .env / certs/ /
                            #   manifests/prometheus.yml / manifests/otel-collector/{config.yaml,env} /
                            #   manifests/shared-spans/ runtime jsonl
                            # NOTE: --purge keeps the offline image-bundle dir (../agent-platform-images-*/)
   ./uninstall.sh --purge -y  # skip the --purge confirmation prompt
────────────────────────────────────────────────────────────
EOF