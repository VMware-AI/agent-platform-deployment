# agent-platform-deployment

Deployment artifacts for the **agent platform** — control-plane backend (Go),
litellm data-plane gateway, postgres, redis, prometheus, a static-frontend
container, and the marketplace-api agent/skill package registry. The same
components are packaged into **four deployment flavors** from a single source
tree.

## Four deployment flavors

| Flavor | Form | DB | Replicas | Use for |
|---|---|---|---|---|
| `dc-standalone` | docker-compose | shared (control plane + litellm) | 1 | single-node dev / demo |
| `dc-distribution` | docker-compose | separate (`agent-pg` + `litellm-pg`) | 1 | local multi-service dev |
| `k8s-standalone` | Helm chart | self-contained StatefulSet | 1 | small k8s clusters (dev / edge) |
| `k8s-ha` | Helm chart | external (managed PG/Redis) | ≥2 | production HA |

> Each k8s flavor carries its own **complete** Helm chart under
> `k8s/<flavor>/manifests/helm/` (Chart.yaml + templates + values files).
> Pick a flavor and `helm template <chart> -f values-<flavor>.yaml` directly.

## Layout

```
.
├── Makefile                         # 13 targets, see `make help`
├── README.md
├── CHANGELOG.md
├── LICENSE
├── origin-images-list.txt           # canonical image:tag list
│
├── common/                          # shared config + scripts (single source of truth)
│   ├── litellm-config.yaml          # litellm runtime config
│   └── scripts/
│       ├── preflight.sh             # docker / kubectl / arch / disk checks
│       ├── load-images.sh           # docker load -i + SHA256 verify
│       ├── generate-secrets.sh      # produce mode-600 .env from .env.example
│       └── render-templates.sh      # pure-shell envsubst for k8s-raw (kept for dev)
│
├── docker-compose/
│   ├── README.md
│   ├── standalone/                  # dc-standalone — fully self-contained per-flavor dir
│   │   ├── install.sh               #   - manifest.yaml, .env.example, README.md
│   │   ├── verify.sh                #   - install.sh, verify.sh, uninstall.sh
│   │   ├── uninstall.sh             #   - scripts/ (symlinks → ../../common/scripts/)
│   │   ├── manifest.yaml            #     config/  (copy of ../../common/litellm-config.yaml)
│   │   ├── .env.example             #     manifests/, scripts/, config/
│   │   ├── README.md
│   │   ├── prometheus.yml.tmpl
│   │   ├── grafana/
│   │   ├── manifests/               #     docker-compose.yml + init-db.sh
│   │   ├── scripts/                 #     preflight + load-images + generate-secrets
│   │   └── config/                  #     litellm-config.yaml
│   ├── distribution/                # dc-distribution — same shape as dc-standalone
│   │   ├── docker-compose.yml       #   (manifests/docker-compose.yml +
│   │   ├── install.sh               #    manifests/litellm/docker-compose.yml)
│   │   ├── verify.sh
│   │   ├── uninstall.sh
│   │   ├── manifest.yaml
│   │   ├── .env.example
│   │   ├── README.md
│   │   ├── config/
│   │   ├── manifests/
│   │   │   ├── docker-compose.yml
│   │   │   └── litellm/docker-compose.yml
│   │   └── scripts/                 #   preflight + load-images + generate-secrets
│
├── k8s/
│   ├── README.md
│   ├── standalone/                  # k8s-standalone — same shape
│   │   ├── install.sh               #   installs manifests/helm/ with values-standalone.yaml
│   │   ├── verify.sh
│   │   ├── uninstall.sh
│   │   ├── manifest.yaml
│   │   ├── .env.example
│   │   ├── README.md
│   │   ├── config/
│   │   ├── manifests/helm/          #   self-contained Helm chart for this flavor
│   │   │   ├── Chart.yaml
│   │   │   ├── values.yaml          #   defaults (flavor: standalone)
│   │   │   ├── values-standalone.yaml
│   │   │   ├── values-ha.yaml       #   reference only — equivalent to HA's overlay
│   │   │   └── templates/           #   (15 templates)
│   │   └── scripts/
│   └── ha/                          # k8s-ha — same shape (own chart, values-ha.yaml)
│       ├── install.sh
│       ├── verify.sh
│       ├── uninstall.sh
│       ├── manifest.yaml
│       ├── .env.example
│       ├── README.md
│       ├── config/
│       ├── manifests/helm/          #   self-contained Helm chart for this flavor
│       └── scripts/
```

## Build & ship

```bash
make help                       # list all targets
make package-dc-standalone     # build dc-standalone self-contained tarball
make package-dc-distribution   # build dc-distribution self-contained tarball
make package-k8s-standalone    # build k8s-standalone self-contained tarball (helm-based)
make package-k8s-ha            # build k8s-ha self-contained tarball (helm-based)
make package-all               # build all 4 per-flavor tarballs
# Optional — build your OWN offline image bundle if you need one
make package-images-amd64      # build linux/amd64 offline image bundle (from origin-images-list.txt)
make package-images-arm64      # build linux/arm64 offline image bundle (from origin-images-list.txt)
make package-images            # build BOTH per-arch offline image bundles
# Optional — build the marketplace agent-package bundle (~441MB)
make package-marketplace-dist  # build agent packages + skill zips (from agent-marketplace-packages/dist)
make clean                     # rm -rf dist/ and /tmp/render
```

Each per-flavor tarball is **fully self-contained**: extract → `cp .env.example .env`
→ edit → `./install.sh`.

> 📦 **Marketplace agent packages ship separately.** The agent tarballs +
> skill zips are ~441MB, so they're a standalone bundle
> (`agent-platform-marketplace-dist-<v>.tar.gz`) rather than part of the
> flavor tarball. Extract it as a sibling of the flavor tarball and
> `install.sh` picks it up; without it the stack still installs, just with an
> empty agent catalog. Currently only `dc-standalone` consumes it — but the
> bundle itself is flavor-agnostic, and `install.sh` also finds it at the
> repo root / in the repo's `dist/` in a source checkout, or wherever
> `--marketplace-dist=<dir>` points.

> 📦 **This release does NOT ship an offline image bundle.** The default
> install path pulls images directly from `quay.io/vmware-ai/<image>` at
> install time — the target host must have registry access.
>
> If you need an offline / air-gapped install, build your own bundle on a
> host that has `quay.io` access, using the canonical image list as input.
> Pick the per-arch bundle matching your target host (`amd64` for x86_64,
> `arm64` for aarch64), extract it as a sibling of the flavor tarball —
> `install.sh` auto-loads it — or pass
> `--images=<path-to-images.tar.gz>` explicitly. See
> [**Offline install**](#offline-install-build-your-own-image-bundle) below.

## Install on a target machine

### Online install (default)

Target host must be able to reach `quay.io`. Extract the flavor tarball
and run install.sh — it pulls all images from the registry as part of
the install:

```bash
tar -xzf agent-platform-dc-standalone-<ver>.tar.gz    # → ./agent-platform-dc-standalone-<ver>/
cd agent-platform-dc-standalone-<ver>
cp .env.example .env
# Edit .env: set EXTERNAL_IP, etc.
./install.sh
```

`install.sh` flags:
- `--env-file=<path>`         (default: searches `./.env`)
- `--images=<path>`           (default: `./<flavor-root>/../agent-platform-images-*/images/images.tar.gz` if a sibling bundle exists; otherwise pulls from the registry)
- `--skip-image-load`         (skip the image-acquisition step entirely; the registry pull or `docker load` is also skipped)
- `--namespace=<name>`        (k8s-* only; default `agent-platform`)
- `--marketplace-dist=<dir>`  (dc-standalone only; the agent-package bundle to seed the catalog from — default: the sibling `../agent-platform-marketplace-dist-*/dist`, or the repo's `dist/` in a source checkout)

For k8s-ha, `PG_HOST`, `REDIS_HOST`, and `INGRESS_HOST` are **required**
in your `.env` — install.sh validates this before doing anything.

### Offline install (build your own image bundle)

The canonical image list is [`origin-images-list.txt`](origin-images-list.txt)
— one `<repo>:<tag>` per line. The list is the single source of truth
for every image the stack pulls at install time; to upgrade, bump the
manifest's default image refs and this list together.

| Image | Role |
|---|---|
| `quay.io/vmware-ai/litellm:v1.89.4` | LiteLLM data plane |
| `quay.io/vmware-ai/agent-platform-backend:latest` | backend control plane |
| `quay.io/vmware-ai/agent-platform-console:latest` | console SPA + nginx |
| `quay.io/vmware-ai/postgres:16` | postgres |
| `quay.io/vmware-ai/redis:7` | redis |
| `quay.io/vmware-ai/prometheus:v3.5.4` | prometheus |
| `quay.io/vmware-ai/grafana:10.4.0` | grafana |
| `quay.io/vmware-ai/opentelemetry-collector-contrib:0.110.0` | OTel collector (request-log ingest) |
| `quay.io/vmware-ai/agent-marketplace-api:latest` | marketplace-api (agent packages + skills) |

**Build a per-arch offline bundle on a host with `quay.io` access:**

```bash
# Pick the arch matching your target host.
case "$(uname -m)" in
  x86_64)  IMG_ARCH=linux/amd64 ;;
  aarch64|arm64) IMG_ARCH=linux/arm64 ;;
esac

# Build a self-contained <dist>/agent-platform-images-<ver>-<arch>/ tree
# (manifest.yaml + images/images.tar.gz + images/SHA256SUMS) and tar it up.
make package-images-${IMG_ARCH#linux/}      # e.g. make package-images-amd64
```

Or build by hand if you don't want to use the Makefile:

```bash
# Pull each image at the target arch and save to a single tarball.
while read -r img; do
  [[ -z "$img" || "$img" == \#* ]] && continue
  docker pull --platform="${IMG_ARCH}" "$img"
done < origin-images-list.txt
docker save --platform="${IMG_ARCH}" \
  -o images.tar $(grep -v '^#' origin-images-list.txt | grep -v '^$')
gzip images.tar
sha256sum images.tar.gz > SHA256SUMS
```

**Install on the offline target:**

```bash
# Bring the image bundle to the target host (scp, sneakernet, etc.),
# extract it as a sibling of the flavor tarball, and let install.sh
# auto-discover it.
tar -xzf "agent-platform-images-<ver>-${IMG_ARCH_SHORT}.tar.gz"   # → ./agent-platform-images-<ver>-amd64/
tar -xzf agent-platform-dc-standalone-<ver>.tar.gz                # → ./agent-platform-dc-standalone-<ver>/
cd agent-platform-dc-standalone-<ver>
cp .env.example .env
./install.sh    # auto-loads ../agent-platform-images-<ver>-${IMG_ARCH_SHORT}/images/images.tar.gz
```

Or point `install.sh` at an explicit path with `--images=<path>` if the
sibling-discovery glob doesn't match your layout.

## Quick recipes

### Local dev (dc-standalone)

```bash
cd docker-compose/standalone
./install.sh                       # auto-detects source-tree mode, brings up the stack
# install.sh prints the LITELLM_MASTER_KEY and the backend env vars you need
```

### Production-ish k8s-ha (from release tarball)

```bash
# 1) Extract the per-flavor tarball. If your cluster can't reach quay.io,
#    also extract a per-arch offline image bundle (see "Offline install"
#    above) as a sibling first.
tar -xzf agent-platform-k8s-ha-<ver>.tar.gz
cd agent-platform-k8s-ha-<ver>
# 2) Write your env (or copy from the bundled .env.example)
cp .env.example .env
./scripts/generate-secrets.sh .env .env.example    # fills random secrets + SECRETS_ENCRYPTION_KEY
# 3) Edit .env: set PG_HOST=..., REDIS_HOST=..., INGRESS_HOST=..., BACKEND_REPLICAS=3, ...
# 4) Install (helm template + kubectl apply + verify + banner)
./install.sh
```

### Direct helm install (dev only)

```bash
helm install agent-platform k8s/standalone/manifests/helm/ \
  -f k8s/standalone/manifests/helm/values.yaml \
  -f k8s/standalone/manifests/helm/values-standalone.yaml \
  --namespace agent-platform --create-namespace

# HA: same chart layout, swap to k8s/ha/ and overlay values-ha.yaml
helm install agent-platform k8s/ha/manifests/helm/ \
  -f k8s/ha/manifests/helm/values.yaml \
  -f k8s/ha/manifests/helm/values-ha.yaml \
  --set postgres.external.host=my-pg.example.com \
  --set redis.external.host=my-redis.example.com \
  --set secrets.litellmMasterKey=sk-... \
  --set secrets.litellmSaltKey=$(openssl rand -hex 16) \
  --set secrets.postgresUsername=agentplatform_user \
  --set secrets.postgresPassword=$(openssl rand -hex 16) \
  --set secrets.postgresDatabase=agentplatform \
  --set secrets.backendAdminBootstrapPassword=$(openssl rand -hex 16) \
  --namespace agent-platform --create-namespace
```

## Conventions

- **Image refs** use envsubst defaults so an out-of-the-box install works
  without a `.env`:
  `BACKEND_IMAGE=quay.io/agent-platform-backend:v0.0.1-20260625`,
  `LITELLM_IMAGE=quay.io/vmware-ai/litellm:v1.89.4`.
- **Postgres** is shared in `dc-standalone` and `k8s-standalone` (DB
  `agentplatform` for the backend, DB `litellm` for the data plane,
  both on the same StatefulSet / service). In `dc-distribution` and
  `k8s-ha` they're separate.
- **All components are single-replica in standalone**; HA flavors are
  ≥2-replica with anti-affinity, HPA, and PDB.
- **Frontend** is a single nginx container that serves the built SPA and
  reverse-proxies `/api/` → `backend:8080` and `/litellm/` → `litellm:4000`.
  In standalone, exposed via NodePort 30080; in HA, via the Ingress.
- **Secrets** in source are `REPLACE_ME` placeholders. `install.sh` /
  `generate-secrets.sh` / `helm --set` are the only paths that produce
  real secret values, and they are never written back to source.

## Status

| What | Status |
|---|---|
| 4 deployment flavors | ✅ per-flavor self-contained dirs (each is its own install source) |
| Helm chart (15 templates) | ✅ client-side lint green |
| `common/` shared scripts + configs | ✅ pure shell, no external deps |
| Per-flavor `install.sh` / `verify.sh` / `uninstall.sh` | ✅ end-to-end install / health-check / uninstall |
| `Makefile` (16 targets) | ✅ `make help` lists them; `test` / `lint` / `package-*` green |
| `make package` (full release tarball) | ✅ 5 self-contained tarballs under `dist/` |
| Server-side `helm template --validate` | ⚠️ helm not installed locally; CI should run this |
| End-to-end `kubectl apply` against a real cluster | ⚠️ no cluster available locally |

See [CHANGELOG.md](CHANGELOG.md) for the full per-session change log.