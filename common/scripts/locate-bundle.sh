#!/usr/bin/env bash
# locate-bundle.sh — single source of truth for "where is the sibling
# release bundle?".
#
# SOURCED (not executed) by the per-flavor install.sh scripts:
#
#     . "${SCRIPT_DIR}/scripts/locate-bundle.sh"
#
# Two release bundles ship NEXT TO a flavor dir, not inside it:
#
#   * the offline image bundle  → agent-platform-images-<v>-<arch>/
#   * the marketplace dist      → agent-platform-marketplace-dist-<v>/
#
# `make package-images` / `make package-marketplace-dist` build those dirs
# under dist/, and the operator ships the tarball to the target host and
# extracts it as a SIBLING of the flavor dir:
#
#     <deploy-root>/
#       agent-platform-images-<v>-amd64/
#       agent-platform-marketplace-dist-<v>/
#       agent-platform-dc-standalone-<v>/      ← the flavor dir
#
# In a source checkout the flavor dir sits one level deeper
# (docker-compose/standalone/), so the same "sibling" rule resolves
# differently — the repo-root candidates are probed as well.
#
# API:
#   bundle_repo_root <flavor-root>
#       Echo the source checkout's root, or nothing when running from a
#       released tarball. Marker: the repo's common/scripts/ dir, which
#       only exists in a checkout.
#
#   locate_bundle <flavor-root> <bundle-prefix> <inner-path> [repo-root] [required-file]
#       Echo the first candidate that exists, exit 1 if none.
#       <bundle-prefix>  matched as <prefix>-<suffix>   (e.g. agent-platform-images)
#       <inner-path>     path inside the bundle dir      (e.g. images/images.tar.gz)
#       [repo-root]      when given, also probe <repo-root>/<prefix>-*/… and
#                        <repo-root>/dist/<prefix>-*/…  (the build output of
#                        `make package-*`)
#       [required-file]  when given, the resolved path must contain it
#                        (e.g. index.json for the marketplace dist)
#
#       The sibling candidate is always probed FIRST, so the release layout
#       never changes behaviour. The repo-root candidates only kick in when
#       no sibling exists — which in practice means "source checkout".
#
#       When several bundles match, the FIRST one wins (lexicographic).
#       Extract only the bundle you want next to the flavor dir, or pass
#       --images= / --marketplace-dist= to pick one explicitly.

# Echo the source checkout's root for a given flavor dir. Empty in a
# released tarball — there is no repo, only the operator's own dirs.
bundle_repo_root() {
  local flavor_root="${1:-}"
  if [[ -n "${flavor_root}" && -d "${flavor_root}/../../common/scripts" ]]; then
    (cd "${flavor_root}/../.." && pwd)
  fi
  return 0
}

# locate_bundle <flavor-root> <bundle-prefix> <inner-path> [repo-root] [required-file]
locate_bundle() {
  local flavor_root="${1:-}" prefix="${2:-}" inner="${3:-}"
  local repo_root="${4:-}" required="${5:-}"
  local base base_norm candidate

  shopt -s nullglob
  for base in "${flavor_root}"/../"${prefix}"-*/ \
              "${repo_root:-/nonexistent}"/"${prefix}"-*/ \
              "${repo_root:-/nonexistent}"/dist/"${prefix}"-*/; do
    # Normalise the ".." out of the path before probing / printing it.
    base_norm="$(cd "${base}" 2>/dev/null && pwd)" || continue
    candidate="${base_norm}/${inner}"
    [[ -e "${candidate}" ]] || continue
    if [[ -n "${required}" && ! -e "${candidate}/${required}" ]]; then
      continue
    fi
    shopt -u nullglob
    printf '%s\n' "${candidate}"
    return 0
  done
  shopt -u nullglob
  return 1
}

# Sourced: always exit 0 so callers can chain the source with `||`.
true
