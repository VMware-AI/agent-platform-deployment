# Changelog

All notable changes to this deployment repository will be documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **`--marketplace-dist=<dir>` + `MARKETPLACE_DIST_DIR`** — the
  agent-package bundle's location is now overridable instead of being
  pinned to "a sibling of the flavor dir". `install.sh` resolves it in
  this order (first hit wins): the `--marketplace-dist` flag, then
  `MARKETPLACE_DIST_DIR` (from `.env` or the shell env), then
  `<flavor-root>/../agent-platform-marketplace-dist-*/dist` (the release
  layout — unchanged), then, **in a source checkout only**, the repo root
  `agent-platform-marketplace-dist-*/dist` and the repo's
  `dist/agent-platform-marketplace-dist-*/dist` (the output of
  `make package-marketplace-dist`). The flag accepts either the `dist/`
  dir (the one holding `index.json`) or the bundle dir containing it.
  - The last two candidates matter because the bundle is a **flavor-agnostic**
    release artifact — extracting it once at the repo root serves every
    flavor, and a source checkout no longer needs a second 441MB copy
    unpacked under `docker-compose/`.
  - The release layout is untouched: candidate 3 is still probed first, and
    candidates 4/5 only apply when the repo's `common/scripts/` marker
    exists (i.e. a checkout, never a released tarball).
- **`common/scripts/locate-bundle.sh`** — the single source of truth for
  "where is the sibling release bundle?". Every flavor's `install.sh` now
  sources it, so the offline-image-bundle lookup no longer differs per
  flavor. The Makefile copies it into each flavor tarball's `scripts/`.
- **marketplace-api service in `dc-standalone`** — the
  `agent-marketplace-packages` registry joins the compose stack as a new
  service. It serves the agent package catalog, the skill zips, and the
  per-package `config/schema.json` contract; the backend syncs the catalog
  into `agent_marketplace_templates` and proxies skill upload/download +
  the schema through to the console.
  - New env knobs on the backend: `MARKETPLACE_API_BASE_URL`,
    `MARKETPLACE_API_USERNAME`, `MARKETPLACE_API_PASSWORD`,
    `MARKETPLACE_API_INSECURE`, `MARKETPLACE_SYNC_INTERVAL_SECONDS`,
    `MARKETPLACE_DATA_DIR`.
  - `MARKETPLACE_API_BASE_URL` is used for **two** consumers — the backend's
    own sync/proxy calls, and the value stamped into the agent VMs' guestinfo
    (the OVA's firstboot script runs `agentpkg login --server $URL` against
    it). It therefore has to be reachable from the agent VMs, not just from
    the backend container. `install.sh` defaults it to
    `https://${EXTERNAL_IP}:${MARKETPLACE_PORT:-8443}`.
  - `MARKETPLACE_API_PASSWORD` is generated on first install (48-char hex)
    and is the same credential the agent VMs authenticate with.
  - The backend's logo cache (`MARKETPLACE_DATA_DIR`) is bind-mounted to the
    host so the per-template logos survive a container recreation.
  - `marketplace-api` terminates TLS with the console's certificate
    (`SSL_CERT_PATH` / `SSL_KEY_PATH`), so the endpoint is self-signed by
    default — the backend skips verification
    (`MARKETPLACE_API_INSECURE=true`), the VMs use `--skip-cert-verify`.
  - New host port `${MARKETPLACE_PORT:-8443}`, bound to `BIND_IP` — it has to
    be open to the agent VM network, not just the management network.
  - `marketplace-api` carries a compose healthcheck. The image has no
    curl/wget/python3, so the probe goes through `openssl s_client` against
    the anonymous `/api/v1/health` endpoint (`s_client` does not verify the
    peer certificate by default, so the self-signed console cert is fine).
    Nothing depends on it — the backend treats an unreachable upstream as a
    soft failure — it only makes `docker compose ps` report `healthy`.
  - The console-facing marketplace endpoints live under the backend's
    **`/v1/`** prefix (`/v1/skills/upload`, `/v1/skills/download/...`,
    `/v1/skills/version/...`, `/v1/marketplace/agents/.../config/schema`),
    matching the console image's existing nginx `location ^~ /v1/` proxy —
    no extra nginx location is needed. The backend's *outbound* calls to
    marketplace-api keep marketplace-api's own `/api/v1/...` shape; only the
    browser-facing side moved.
  - The observability CSV exports (`/v1/observability/request-logs/export`,
    `/v1/observability/audit-logs/export`) moved to `/v1/` as well. They
    were unreachable from the console since they were introduced — the
    console called them under `/api/`, which the production nginx template
    has no `location` for, so they fell through to the SPA fallback and
    downloaded an HTML page named `export` with a 200. **Both need the
    rebuilt backend + console images** (`/v1/...`); the published
    `latest`/`v0.2.0` tags still carry the old `/api/` paths.

### Fixed
- **`make package-dc-distribution` failed outright.** The target copied
  `common/prometheus.yml`, but that file was deleted in `8543019` (the
  self-contained-trees refactor) — so the release build for the
  `dc-distribution` flavor never completed. The flavor now owns its config
  dir (`docker-compose/distribution/config/`), like the other flavors do.
- **The `dc-distribution` litellm substack bind-mounted a path that did not
  exist.** Its compose file mounted `../../../common/litellm-config.yaml`
  and `../../../common/prometheus.yml`. The `common/` dir lives at the repo
  root, so from `manifests/litellm/` the correct relative path is
  `../../config/` — the flavor's own config dir. The old path resolved
  neither in the source checkout (`docker-compose/common/`) nor in the
  released tarball (outside the flavor dir entirely), so `docker compose up`
  would have mounted an empty directory over `/app/config.yaml` and litellm
  would have started with no config at all.
- **The `dc-distribution` litellm config pointed redis at a host that does
  not exist.** `redis_host: "redis"` / cache `host: "redis"` name the
  *standalone* flavor's service. In the distribution flavor the litellm
  substack's service is `litellm-redis` (it runs in its own compose
  project), so litellm logged `Error -2 connecting to redis:6379. Name or
  service not known` on every startup and its cache/cooldown store was
  dead. (`DATABASE_URL` in the same compose file correctly said
  `litellm-postgres` — only redis was missed.)
- **Prometheus could not scrape litellm in the `dc-distribution` flavor.**
  Its scrape config carried no bearer token, so litellm answered `/metrics`
  with 401 and the `litellm-proxy` target stayed DOWN while the stack
  looked healthy. The flavor now ships `config/prometheus.yml.tmpl` and
  renders it at install time with `LITELLM_MASTER_KEY`, the same pattern
  the `dc-standalone` flavor already uses; `verify.sh` now asserts the
  scrape target is actually UP.
- **`dc-distribution` never generated `LITELLM_MASTER_KEY`.** Its
  `.env.example` lists the key as a commented-out reference, and
  `generate-secrets.sh` only rewrites *uncommented* `KEY=` lines — so the
  key stayed empty, the litellm container got `LITELLM_MASTER_KEY=` and
  litellm had no usable master key. `install.sh` now auto-fills the
  critical secrets (as `dc-standalone`'s does).
- **The two `dc-distribution` compose projects both bound host port 6379.**
  The parent stack published `agent-redis` on `127.0.0.1:6379` and the
  litellm substack published `litellm-redis` on `127.0.0.1:6379` — the
  second bind always failed with "port is already allocated", so the
  flavor could not be installed at all. The litellm substack now uses 6380
  (mirroring how `litellm-postgres` already used 5433 to dodge the
  parent's 5432).
- **The `dc-distribution` parent stack pulled images from Docker Hub, not
  from the mirror the release bundles.** It hardcoded `postgres:16` and
  `redis:7`, but `origin-images-list.txt` (what `make package-images`
  builds the offline bundle from) carries `quay.io/vmware-ai/postgres:16`
  and `quay.io/vmware-ai/redis:7`. An air-gapped install would have found
  neither image in the bundle and tried to pull from Docker Hub. Both
  stacks now resolve `${IMAGE_REGISTRY}/${X_IMAGE}`, so the defaults match
  the canonical list and `IMAGE_REGISTRY` — already documented as the knob
  to change — actually works.
- **`dc-distribution`'s postgres healthcheck named a user that does not
  exist** (`agentplatform-user` vs the actual `agentplatform_user`), so the
  check could never report ready.
- **The `dc-distribution` parent containers were not findable by name.**
  The parent stack set no `container_name`, so compose named them
  `agent-platform-agent-postgres-1` while `verify.sh` looked for
  `agent-postgres` — the smoke test reported both parent containers as
  "not running" on a perfectly healthy install. Both now set an explicit
  `container_name`.
- **The `dc-distribution` smoke test raced litellm's first boot.** The
  backend runs ent migrations on first boot and needs ~30-60 s before it
  answers, so a cold install reported a false "litellm liveliness"
  failure. `verify.sh` now polls for it, like `dc-standalone`'s does.
- **The self-built offline image bundle was looked for under the wrong
  name.** `k8s-standalone`, `k8s-ha` and `dc-distribution` looked for a
  hardcoded `../images/images.tar.gz`, but `make package-images` produces
  `agent-platform-images-<v>-<arch>/` — the sibling name the docs tell
  operators to use. Their READMEs compounded it by documenting
  `tar -xzf agent-platform-images-<ver>.tar.gz # → ./images/` and a flavor
  dir named `k8s-standalone/` (the tarball extracts to
  `agent-platform-k8s-standalone-<ver>/`). An operator following the docs
  therefore got *"images bundle not found"*. All three now glob for the
  canonical `../agent-platform-images-*/images/images.tar.gz` first (the
  bare `images/` name stays as a fallback).
- **A fresh install could never bring the backend up.**
  `generate-secrets.sh` filled `ADMIN_BOOTSTRAP_PASSWORD` with
  `openssl rand -hex 16` — and plain hex only ever emits `[0-9a-f]`, so it
  can never contain an uppercase character. The backend's password policy
  (`auth.ValidatePasswordStrength`: upper + lower + digit) rejected it
  with *"password must include upper, lower, and digit characters"*, and
  the backend retried seeding the admin user forever — never serving
  `/healthz`, so the whole stack came up half-dead. The generator now
  produces a policy-compliant password (base64, verified to contain all
  three character classes before it is used).
  - Found by running the complete install from scratch: the first
    `./install.sh` on a fresh checkout generates `.env` from
    `.env.example` and the backend then never became healthy.
- **`MARKETPLACE_API_USERNAME` had to be non-empty, and it was empty.** The
  backend's marketplace client only attaches the Basic-Auth header when the
  username is non-empty (`if c.cfg.Username != "" { req.SetBasicAuth(...) }`)
  — an empty value means *no* Authorization header at all, and marketplace-api
  answers 401 to every catalog / skills / config-schema request. The upstream
  only ever compares the *password*, so the label itself is irrelevant, but
  the field has to be present. The compose file now defaults it to
  `marketplace` (which is also what marketplace-api records when it sees an
  empty username), and `.env.example` documents the constraint.
  - `agentpkg` on the VM side is unaffected — it hardcodes the username
    `agentpkg`.
- **The bundled skills were never reachable.** `marketplace-api` serves
  skills from `skills_dir`, which upstream defines as a **flat** directory
  (`<skills_dir>/skills-index.json` + `<name>-<src>-<ver>.zip` + `.sha256`
  sidecars, all in one directory — see `agent-marketplace-packages`
  `internal/repo/dir.go`). The dist bundle instead ships
  `dist/skills-index.json` + `dist/skills/*.zip`, i.e. the index and the
  zips in *different* directories. Installing the bundle into the read-only
  `dist/` mount therefore left the skill catalog empty (`skills=0`) even
  though the agent catalog synced fine. `install.sh` now flattens the
  bundled skills into the writable `manifests/marketplace/skills/` mount.
  - Staging happens only on first install (when the skills dir has no
    `skills-index.json`): that directory is also the upload target, and an
    upload rewrites the index there — a re-run must not clobber it.
- **`install.sh` no longer replaces the `marketplace/dist/` directory
  inode.** `manifests/marketplace/dist/` is a bind-mount source, so the
  previous `rm -rf` + `mkdir` left already-running `marketplace-api`
  containers holding a mount to the deleted inode — the container saw
  `index.json` disappear and logged `reload failed, keeping old agents
  index … no such file or directory` every 10 s while the host side looked
  perfectly fine. The directory is now emptied in place
  (`find -mindepth 1 -delete`), which keeps the mount valid.
- **The skills staging now self-heals.** It used to stage the bundled
  skills only when `skills-index.json` was absent, which left a broken
  state unrepaired: index present but the zips gone → the API's reload
  fails validation (`reload skills index: validate failed, keeping old`),
  the skill catalog silently empties, and the host directory looks fine.
  The index is still only staged when missing (an upload rewrites it — the
  upstream merges the new skill into it — so a re-run must not clobber the
  operator's uploads), but the **zips are always topped up** to match.
- **install.sh waits for the backend before running the smoke test.** The
  backend runs its ent migrations on first boot and needs ~30-60 s before
  `/healthz` answers, so every cold install reported a false
  `backend liveness` failure. install.sh now polls `/healthz` (bounded at
  120 s) before handing over to verify.sh.
- **`verify.sh`'s otel-collector probe was a false negative.** The check
  assumed the collector rejects an empty protobuf body with 4xx/415;
  collector 0.110.0 answers **200** (an empty `ExportTraceServiceRequest`
  is a valid message). Any HTTP response now counts as "listening" — only
  `000` (connection refused) fails.
- **install.sh's staged TLS key is now gitignored.** The operator's cert and
  key are staged into `manifests/` (compose resolves relative bind-mount
  paths against the compose file's directory), which left a private key
  showing up as an untracked file in every `git status`.
- **Rotating the database password silently did nothing.** The postgres
  image applies `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` **only
  while it initialises `PGDATA`** — the entrypoint reads them in
  `docker_init_database_dir` and ignores them on every later boot. The live
  database therefore kept the identity it was created with while `.env` kept
  whatever the operator last edited, and the apps (which build `DATABASE_URL`
  from the current `.env`) failed with `password authentication failed` /
  Prisma `P1000`. The documented workaround — `down -v` — throws away every
  row of real data to fix a credential.
  - `install.sh` now treats `.env` as the single source of truth and aligns
    the **live** database to it on every install: the role's password is
    reset, a renamed `POSTGRES_USER` is created (`SUPERUSER`), a renamed
    `POSTGRES_DB` is created. The data is untouched.
  - It can do that without knowing the *current* password, because the
    image's `pg_hba.conf` keeps `local all all trust` and `host all all
    127.0.0.1/32 trust` — a connection from inside the container over the
    loopback interface needs no credentials. install.sh connects over TCP
    (`-h 127.0.0.1`) rather than the unix socket on purpose: that is what
    distinguishes the entrypoint's init-phase temporary server (socket
    only, `listen_addresses=''`) from the real one.
  - The stack now comes up in two phases — the database first, then the
    reconcile, then everything else — so the applications never start
    against a database they cannot authenticate to.
  - The password is applied through a mode-600 temp file rather than a
    command line, so it never appears in the process list. A single quote is
    escaped by doubling it (`standard_conforming_strings = on`).
- **The postgres healthcheck could report "healthy" before the database
  existed.** It probed the unix socket, and the entrypoint's init-phase
  temporary server answers there too — so `depends_on: service_healthy`
  (litellm, backend) could fire before the volume was initialised. It now
  probes TCP, which only opens once the final server is up.
- **verify.sh could not see a credential drift.** `/healthz` is
  liveness-only (it answers 200 even when the database is unreachable), and
  the backend's *existing* connection pool stays authenticated after a
  password change — so a broken database passed the smoke test until the
  pool happened to recycle. verify.sh now probes `/healthz/ready` (which
  really queries the database and redis) and additionally authenticates
  against the database over the **network** path — the scram rule, not the
  loopback `trust` exemption that would accept any password:
  ```
  ✓ postgres accepts the .env password over the network path
  ✗ postgres REJECTS the .env password (POSTGRES_PASSWORD does not match the volume)
  ```
  It also compares the running container's env against `.env`, which
  catches the case where the container was never recreated after an edit.
- **Every cold install reported a false "prometheus has only 1 active
  up-target" failure.** On a fresh volume litellm needs ~20-40s to migrate
  its schema, and prometheus's first scrape of it fails until then — the
  check ran once, immediately, and gave up. verify.sh now polls for the
  scrape to land (bounded at 60s). The same rewrite also stops a
  not-yet-listening prometheus from tripping `set -o pipefail` and killing
  the script outright instead of reporting a failed check.
- **Rotating `LITELLM_MASTER_KEY` could leave prometheus scraping with the
  old bearer token.** `install.sh` re-renders `manifests/prometheus.yml`
  with the current key, but nothing ever told the running prometheus to
  pick it up — it was left to prometheus's own fsnotify watch on the
  bind-mounted file. That watch does not always fire: inotify does not
  reliably propagate through a bind mount (macOS/OrbStack, Docker
  Desktop's file sharing, some network filesystems), and then prometheus
  keeps the OLD key while litellm has already moved to the new one. The
  symptom is silent and misleading — prometheus reports the litellm
  target DOWN with `401 Unauthorized` while litellm itself is healthy, and
  `verify.sh` fails with "prometheus has only 1 active up-target".
  `install.sh` now renders to a temp file, compares, and signals the
  container (`SIGHUP`) when the config actually changed. The rendered file
  is also written **in place** (same inode): the container bind-mounts
  that exact file, so replacing it (a new inode) would leave the container
  bound to the old one.
- **`CONSOLE_PORT` was a phantom knob — the console's published ports were
  hardcoded.** The flavor's README and both operations manuals told operators
  to set `CONSOLE_PORT=8443` when the host can't bind 443 without
  `CAP_NET_BIND_SERVICE`, but the compose hardcoded `:443:443` and `:80:80`
  and ignored the variable entirely. The failure mode was nasty: setting it
  to a busy port (or to the marketplace's 8443) changed nothing on the
  console, while `install.sh`'s banner printed the *wrong* URL and
  `verify.sh` probed the wrong port and reported "console NOT reachable"
  against a console that was serving perfectly well.
  - The console's two listeners now have their own knobs:
    `CONSOLE_HTTPS_PORT` (default 443 — the URL the operator opens) and
    `CONSOLE_HTTP_PORT` (default 80 — the plain-HTTP entry that redirects).
    The container always listens on 443/80.
  - A legacy `CONSOLE_PORT=80` in an existing `.env` is migrated to
    `CONSOLE_HTTP_PORT` with a printed notice. The old name meant the
    plain-HTTP port and was never honoured, so the value has always meant
    "80" in practice.
  - `ALLOWED_ORIGINS` now follows the console's real origin. A browser's
    `Origin` header carries the port only when it isn't the scheme default,
    so the allowlist entry is `https://<ip>` on 443 and
    `https://<ip>:<port>` otherwise — without this, moving the console
    broke every GraphQL call with a CORS error while the SPA itself still
    loaded.
  - The console image gained `SSL_PUBLIC_PORT` (default 443): its
    plain-HTTP entry redirected to `https://$host/...`, and `$host` carries
    no port, so once the HTTPS entry moved the redirect bounced the browser
    at a dead :443. It now redirects to the published HTTPS port.
  - `verify.sh` probes the console's real HTTPS URL (it used to probe the
    plain-HTTP entry, where a 301 counted as success and the SPA was never
    actually checked) and loads `.env` itself so the probes use the
    installed ports when it is run standalone.

### Changed
- **`normalize_legacy_image_vars` now covers `MARKETPLACE_IMAGE`** — the
  install.sh helper strips a legacy `quay.io/vmware-ai/` prefix from the
  image variables so an operator who copies the old full-ref format does not
  end up with `quay.io/vmware-ai/quay.io/vmware-ai/...`.
- **install.sh waits for the backend's *readiness*, not its liveness, before
  running the smoke test.** `/healthz/ready` actually queries the database
  and redis, so it reflects a backend that is up but cannot reach its
  dependencies — which is exactly the state right after a database
  credential rotation, when the connection pool has to re-authenticate.
  `/healthz` called that "healthy" while the API was still failing every
  query, which produced a false smoke-test failure on each rotation.
- **The offline-install path is now documented end to end.** This release
  ships **no** image bundle — the default install pulls every image from
  `quay.io` — but the docs contradicted each other about it: the k8s
  READMEs showed an image tarball being extracted alongside the release
  tarball, while the root README said no such bundle was published. The
  root README, all four flavor READMEs and both operations manuals now
  spell out the same three steps: **which** images to export
  (`origin-images-list.txt`, with a per-image role table), **how** to
  export them (`make package-images-<arch>`, or the manual
  pull → `docker save` → `sha256sum` loop), and **how to deploy** the
  exported bundle on the target — extract it as a **sibling** of the
  flavor dir, where `install.sh` auto-loads it, or pass
  `--images=<path>`.

### Added (packaging)
- **`make package-marketplace-dist`** — builds
  `agent-platform-marketplace-dist-<v>.tar.gz` (~441MB) from the
  `agent-marketplace-packages` repo's `dist/`. The agent packages ship as a
  separate bundle because `marketplace-api` refuses to start on an incomplete
  `dist/` — it needs `dist/index.json` plus every tarball the index
  references, with matching sha256 sidecars. `install.sh` picks the bundle up
  when the operator extracts it as a sibling of the flavor tarball; without it
  the flavor still installs, just with an empty agent catalog (the
  `manifests/marketplace/seed/` fallback). Not part of `package-all` — only
  `dc-standalone` consumes it today.

### Fixed
- **`.env.example` was gitignored and had never been committed** — the
  `!.env.example` negation sat *before* the `docker-compose/**/.env.*` /
  `k8s/**/.env.*` patterns, and later gitignore patterns win, so every
  flavor's env template was silently un-tracked. Since the Makefile's
  `package-*` targets `cp` those files, a fresh clone could not build a
  release tarball at all. The negation now sits last, and the four flavors'
  `.env.example` files are tracked again.

## [0.0.1] - 2026-08-05

### Changed
- **Self-contained per-flavor release tarballs**. The single monolithic
  `agent-platform-<v>.tar.gz` has been replaced by **4 separate tarballs**,
  one per deployment flavor:
  - `agent-platform-dc-standalone-<v>.tar.gz`
  - `agent-platform-dc-distribution-<v>.tar.gz`
  - `agent-platform-k8s-standalone-<v>.tar.gz` (helm-based)
  - `agent-platform-k8s-ha-<v>.tar.gz` (helm-based)
  Each per-flavor tarball is **fully self-contained**: `install.sh`,
  `verify.sh`, `uninstall.sh`, `manifest.yaml`, `.env.example`,
  `config/` (litellm-config, prometheus), `manifests/`, `scripts/` —
  everything the operator needs is at the tarball root.
  - **Note**: this release ships **no offline image bundle**. `install.sh`
    pulls the images listed in `origin-images-list.txt` directly from
    `quay.io/vmware-ai/<image>`; target hosts must have registry access.
    The `make package-images*` targets are retained for future releases
    that re-introduce the bundle.
- **Per-flavor install.sh / verify.sh / uninstall.sh scripts** — 4
  distinct, purpose-built scripts (no `--flavor` flag, no shared
  multi-flavor dispatcher). k8s-* scripts use `helm template | kubectl
  apply`; dc-* scripts use `docker compose`.
- **Per-flavor .env.example** under `release/envs/<flavor>.env.example`,
  containing ONLY the variables that flavor reads. The 3-way
  inconsistency (common/env.example + docker-compose/.env.example +
  docker-compose/distribution/litellm/.env.example) is gone.
- **`generate-secrets.sh`** now auto-generates `SECRETS_ENCRYPTION_KEY`
  (32-byte hex, written to both `.secrets_encryption_key` and `.env`)
  when the template leaves it empty. Previously this only happened in
  the dev `start.sh` — install.sh would silently pass an empty key to
  the backend.
- **k8s packaging is Helm-only**. The `k8s/{standalone,ha}/raw/`
  directories (28 envsubst-templated YAMLs) have been removed; the
  existing Helm chart at `k8s/helm/agent-platform/` is now the single
  source of truth for both k8s flavors. Each k8s tarball ships the
  full chart under `manifests/helm/`.
- **`k8s/helm/` flattened into the per-flavor trees**. The top-level
  `k8s/helm/agent-platform/` chart has been moved into each flavor's
  own `manifests/helm/` (now a real directory, not a symlink). Both
  `k8s/standalone/` and `k8s/ha/` are fully self-contained — each ships
  Chart.yaml + templates + values files. Two values overlays exist per
  chart (one for the local flavor, one kept for symmetry with the
  sibling flavor). `k8s/helm/` is gone.
- **`Makefile` rewritten** around the per-flavor tarball model: new targets
  `package-dc-standalone`, `package-dc-distribution`,
  `package-k8s-standalone`, `package-k8s-ha`, `package-all` (alias for
  `package`). The `package-images-amd64` / `package-images-arm64` targets
  and `package-images` wrapper remain wired up for future releases but
  are not part of `package-all` for v0.0.1. `lint-yaml` / `lint-helm`
  targets removed (their ruby validators were build-time-only and never
  shipped).

### Removed
- `release/scripts/{install,verify,uninstall}.sh` (replaced by 4
  per-flavor scripts).
- `release/manifest.yaml` (replaced by 5 per-tarball manifests).
- `k8s/standalone/raw/`, `k8s/ha/raw/` (replaced by Helm chart).
- `common/scripts/wait-for.sh` (unused at install; only dev `start.sh`
  used inline `curl`).
- `common/scripts/validate-yaml.rb`, `common/scripts/validate-helm.rb`
  (build-time-only, never shipped in releases).
- `common/docker-tags.txt` (build-time-only).
- `docker-compose/standalone/.env.example`,
  `docker-compose/distribution/litellm/.env.example` (dead docs; the
  canonical templates now live in `release/envs/`).

### Added
- **`agent-platform-backend` and `agent-platform-console` services** to
  `docker-compose/standalone/` (the `dc-standalone` flavor now brings up the
  full stack — UI + backend + litellm + DB — with one `./start.sh`).
  - `backend` runs in-network; uses service names `postgres:5432` and
    `redis:6379` (no `HOST_IP` dance). Mirrors the env-var contract of
    `agent-platform-backend/deploy/start_backend_docker.sh`.
  - `console` is nginx + a static SPA; `BACKEND_BASE_URL=http://backend:8080`
    so /query is proxied to the backend container. Mirrors
    `agent-platform-console/deploy/start_console_docker.sh`.
  - `start.sh` auto-generates `SECRETS_ENCRYPTION_KEY` on first run (writes
    to both `.secrets_encryption_key` and `.env`).
- **Bundled images**: `quay.io/vmware-ai/agent-platform-backend:latest` and
  `quay.io/vmware-ai/agent-platform-console:latest` added to
  `origin-images-list.txt` so `install.sh` pulls them from the registry
  alongside the other images.

### Changed
- `release/scripts/install.sh` post-install banner for `dc-standalone` /
  `dc-distribution` now lists the console, backend (GraphQL + playground),
  litellm, and prometheus URLs (previously only litellm + prometheus).
- `release/scripts/verify.sh` for `dc-standalone` / `dc-distribution` now
  also checks `agent-platform-backend` and `agent-platform-console` containers
  + their HTTP endpoints.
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