#!/usr/bin/env bash
# render-templates.sh — replace ${VAR} / ${VAR:-default} placeholders in
# raw/*.yaml files using values from --env-file. Output is written under
# --dst, preserving directory layout.
#
# This avoids a hard dependency on GNU envsubst (which is not always present
# on a target machine) by doing the substitution with awk.
#
# Usage:
#   render-templates.sh --src=<dir> --dst=<dir> [--env-file=<path>]
#
# Only *.yaml / *.yml files are processed; everything else is copied as-is.
# Errors:
#   - missing env file              → exit 1
#   - unresolved ${VAR} placeholder → exit 2 (we WANT to catch typos)
#
# Semantics:
#   - ${VAR}        → value from env, or left as-is (and reported as error)
#   - ${VAR:-def}   → value from env, else the literal "def"
#   - both forms support the underscore/keyspace [A-Za-z_][A-Za-z0-9_]*

set -euo pipefail

SRC=""; DST=""; ENV_FILE="./.env"
for arg in "$@"; do
  case "${arg}" in
    --src=*)      SRC="${arg#*=}"      ;;
    --dst=*)      DST="${arg#*=}"      ;;
    --env-file=*) ENV_FILE="${arg#*=}" ;;
    *) ;;
  esac
done

[[ -z "${SRC}" || -z "${DST}" ]] && {
  echo "usage: $0 --src=<dir> --dst=<dir> [--env-file=<path>]" >&2
  exit 2
}
[[ -f "${ENV_FILE}" ]] || { echo "ERROR: env file not found: ${ENV_FILE}" >&2; exit 1; }

mkdir -p "${DST}"
err=0

# Build a single awk program that:
#   1) Reads env into an associative array from a side file (we pipe it in).
#   2) Substitutes ${VAR:-default} → env[VAR] if set, else "default".
#   3) Substitutes ${VAR} → env[VAR] if set, else leaves it (caller detects).
# awk doesn't have lookaround, so we use two greedy regex passes — the first
# handles the ${VAR:-...} form, the second handles bare ${VAR}.
read -r -d '' AWK_PROG <<'AWK' || true
BEGIN { FS = "=" }
FNR == NR { if (NF >= 1 && $1 ~ /^[A-Za-z_][A-Za-z0-9_]*$/) ENV[$1] = substr($0, length($1)+2); next }
{
  line = $0
  # 1) ${VAR:-default} — default part is [^}]* (no nested braces in our use)
  out = ""
  while (match(line, /\$\{[A-Za-z_][A-Za-z0-9_]*:-[^{}]*\}/)) {
    pre  = substr(line, 1, RSTART-1)
    full = substr(line, RSTART, RLENGTH)
    body = substr(full, 3, length(full)-3)        # strip ${ and }
    eq   = index(body, ":-")
    name = substr(body, 1, eq-1)
    def  = substr(body, eq+2)
    val  = (name in ENV) ? ENV[name] : def
    out  = out pre val
    line = substr(line, RSTART+RLENGTH)
  }
  out = out line
  line = out
  # 2) bare ${VAR} (with no :-)
  out = ""
  while (match(line, /\$\{[A-Za-z_][A-Za-z0-9_]*\}/)) {
    pre  = substr(line, 1, RSTART-1)
    full = substr(line, RSTART, RLENGTH)
    name = substr(full, 3, length(full)-3)
    if (name in ENV) {
      out = out pre ENV[name]
    } else {
      out = out pre full               # leave unresolved; grep will report
    }
    line = substr(line, RSTART+RLENGTH)
  }
  print out line
}
AWK

while IFS= read -r -d '' f; do
  rel="${f#${SRC}/}"
  out="${DST}/${rel}"
  mkdir -p "$(dirname "${out}")"

  case "${f}" in
    *.yaml|*.yml)
      awk -f <(printf '%s\n' "${AWK_PROG}") "${ENV_FILE}" "${f}" > "${out}"
      if grep -qE '\$\{[A-Za-z_][A-Za-z0-9_]*' "${out}"; then
        echo "WARN: ${rel} still contains unresolved \${...} placeholders" >&2
        grep -nE '\$\{[A-Za-z_][A-Za-z0-9_]*' "${out}" | sed 's/^/    /' >&2 || true
        err=1
      fi
      ;;
    *)
      cp "${f}" "${out}"
      ;;
  esac
done < <(find "${SRC}" -type f -print0)

if [[ ${err} -ne 0 ]]; then
  echo "ERROR: some files have unresolved placeholders" >&2
  exit 2
fi

echo ">>> rendered ${SRC} -> ${DST} (env from ${ENV_FILE})"