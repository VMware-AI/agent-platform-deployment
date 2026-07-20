# agent-platform-deployment

Deployment artifacts for the **agent platform** — control-plane backend (Go),
litellm data-plane gateway, postgres, redis, prometheus, and a static-frontend
container. The same components are packaged into **four deployment flavors**
from a single source tree.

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
│   │   ├── docker-compose.yml       #   - manifest.yaml, .env.example, README.md
│   │   ├── install.sh               #   - install.sh, verify.sh, uninstall.sh
│   │   ├── verify.sh                #   - scripts/ (helpers), config/, manifests/
│   │   ├── uninstall.sh
│   │   ├── manifest.yaml
│   │   ├── .env.example
│   │   ├── README.md
│   │   ├── init-db.sh
│   │   ├── config/                  #     litellm-config.yaml, prometheus.yml.tmpl
│   │   ├── manifests/               #     docker-compose.yml + init-db.sh
│   │   └── scripts/                 #     preflight + load-images + generate-secrets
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
make package-images             # build images tarball (needs docker)
make package-dc-standalone      # build dc-standalone self-contained tarball
make package-dc-distribution    # build dc-distribution self-contained tarball
make package-k8s-standalone     # build k8s-standalone self-contained tarball (helm-based)
make package-k8s-ha             # build k8s-ha self-contained tarball (helm-based)
make package-all                # build all 5 tarballs
make clean                      # rm -rf dist/ and /tmp/render
```

Each per-flavor tarball is **fully self-contained**: extract → `cp .env.example .env`
→ edit → `./install.sh`. The image bundle is discovered automatically as
a sibling (`../images/images.tar.gz`).

## Install on a target machine

Extract the per-flavor tarball + the images tarball as siblings:

```bash
tar -xzf agent-platform-images-<ver>.tar.gz          # → ./images/
tar -xzf agent-platform-k8s-standalone-<ver>.tar.gz  # → ./k8s-standalone/  (or dc-* / k8s-ha)
cd k8s-standalone
cp .env.example .env
./install.sh
```

`install.sh` flags:
- `--env-file=<path>`         (default: searches `./.env`)
- `--images=<path>`           (default: `../images/images.tar.gz`)
- `--skip-image-load`         (skip `docker load`)
- `--namespace=<name>`        (k8s-* only; default `agent-platform`)

For k8s-ha, `PG_HOST`, `REDIS_HOST`, and `INGRESS_HOST` are **required**
in your `.env` — install.sh validates this before doing anything.

## Quick recipes

### Local dev (dc-standalone)

```bash
cd docker-compose/standalone
./install.sh                       # auto-detects source-tree mode, brings up the stack
# install.sh prints the LITELLM_MASTER_KEY and the backend env vars you need
```

### Production-ish k8s-ha (from release tarball)

```bash
# 1) Extract the per-flavor tarball + images tarball as siblings
tar -xzf agent-platform-images-<ver>.tar.gz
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