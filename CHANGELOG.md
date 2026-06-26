# Changelog

All notable changes to this deployment repository will be documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **4 deployment flavors** (out of original plan's "scaffold only"):
  - `k8s/standalone/raw/` — 13 manifests: namespace, backend, litellm, pg,
    redis, frontend, prometheus, secrets. All single-replica; litellm and
    backend share one postgres (DBs `agentplatform` + `litellm`).
  - `k8s/ha/raw/` — 15 manifests: same + ingress + hpa + pdb; pg/redis
    replaced with `ExternalName` Services pointing at managed instances.
  - `k8s/helm/agent-platform/` — single Helm chart, 15 templates, with
    `flavor: standalone|ha` gate and per-flavor values files.
  - `docker-compose/standalone/` and `docker-compose/distribution/` —
    ported from the original dev stacks, now bind-mount `common/`.
- **Pure-shell mini-envsubst** (`common/scripts/render-templates.sh`) —
  implements `${VAR}` and `${VAR:-default}` substitution with awk, with
  strict "fail on unresolved placeholder" semantics. Removes the dependency
  on the `envsubst` binary at install time.
- **`generate-secrets.sh`** — single helper that produces a deployable
  `.env` (mode 600) with random secrets. Used by `install.sh` and both
  compose `start.sh` launchers.
- **`release/scripts/{install,uninstall,verify}.sh`** — full per-flavor
  install/teardown/verify pipelines (preflight → image load → render →
  apply → rollout wait → banner).
- **Makefile** with 13 targets: `package`, `package-images`,
  `package-manifests`, `render-standalone`, `render-ha`, `lint`,
  `lint-yaml`, `lint-helm`, `lint-shell`, `verify`, `test`, `clean`, `tree`.
- **Client-side validators** (`validate-yaml.rb`, `validate-helm.rb`) so
  CI can gate on lint without requiring `helm`, `kubectl`, or `envsubst`
  installed.

### Changed
- Helm chart `values.yaml`: `namespace:` is now a map (`name`, `create`)
  instead of a bare string, matching how `templates/namespace.yaml` reads it.
- All helm templates: replaced `(.Values.flavor | default "standalone")`
  with the simpler `.Values.flavor` (now declared explicitly in `values.yaml`).
- `release/scripts/install.sh`: secrets generation now delegates to
  `common/scripts/generate-secrets.sh` for all 4 flavors (was inline
  sed only for dc-*).
- `docker-compose/{standalone,distribution/litellm}/start.sh`: same
  delegation, fallback inline 2-line generator if helper is missing.

### Removed
- `k8s/helm/deps/` — empty placeholder directory. The chart is
  self-contained; subcharts can be reintroduced later via `helm dependency`.

### Verified
- `make lint` green: 28 raw k8s manifests + 15 helm templates +
  4 docker-compose files all pass client-side validation.
- `make test` green: lint + render both flavors without unresolved
  placeholders.
- `make package-manifests` produces 4 clean manifest tarballs (no
  `.env`, no `id_rsa`, no `password` strings).
- `common/env.example` and `docker-compose/**/.env.example` contain
  placeholder values only — no real secrets in the repo.