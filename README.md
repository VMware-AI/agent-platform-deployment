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
| `k8s-standalone` | k8s raw YAML or Helm chart | self-contained StatefulSet | 1 | small k8s clusters (dev / edge) |
| `k8s-ha` | k8s raw YAML or Helm chart | external (managed PG/Redis) | ≥2 | production HA |

> **raw YAML vs Helm**: `k8s/<flavor>/raw/` is the minimum-viable set of
> envsubst-templated manifests. `k8s/helm/agent-platform/` is a single Helm
> chart with values files (`values-standalone.yaml`, `values-ha.yaml`) that
> produces the same end-state. Pick **raw** for one-off installs and
> **Helm** for multi-environment / CI-driven rollouts.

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
│   ├── env.example                  # master env template
│   ├── litellm-config.yaml          # litellm runtime config
│   ├── prometheus.yml               # prometheus scrape config
│   ├── docker-tags.txt              # pinned image tags for offline bundle
│   └── scripts/
│       ├── preflight.sh             # docker / kubectl / arch / disk checks
│       ├── render-templates.sh      # pure-shell mini-envsubst (no envsubst dep)
│       ├── load-images.sh           # docker load -i + SHA256 verify
│       ├── wait-for.sh              # TCP / HTTP port waiter
│       ├── generate-secrets.sh      # produce mode-600 .env from env.example
│       ├── validate-yaml.rb         # k8s YAML client-side checker (no kubectl)
│       └── validate-helm.rb         # helm template client-side checker (no helm)
│
├── docker-compose/
│   ├── README.md
│   ├── standalone/                  # dc-standalone flavor
│   │   ├── docker-compose.yml
│   │   ├── start.sh                 # up / down / nuke + auto .env gen
│   │   ├── .env.example
│   │   └── init-db.sh
│   └── distribution/                # dc-distribution flavor (parent stack)
│       ├── docker-compose.yml
│       └── litellm/                 # data-plane substack
│           ├── docker-compose.yml
│           ├── start.sh
│           └── .env.example
│
├── k8s/
│   ├── README.md
│   ├── standalone/
│   │   ├── README.md
│   │   └── raw/                     # 13 envsubst-templated manifests
│   │       ├── 00-namespace.yaml
│   │       ├── 01-backend-deployment.yaml     02-backend-service.yaml
│   │       ├── 03-litellm-deployment.yaml     04-litellm-service.yaml
│   │       ├── 05-litellm-configmap.yaml
│   │       ├── 06-postgres-statefulset.yaml
│   │       ├── 07-redis-statefulset.yaml
│   │       ├── 08-frontend-deployment.yaml    09-frontend-service.yaml
│   │       ├── 10-frontend-configmap.yaml     (nginx: SPA + /api/ + /litellm/)
│   │       ├── 11-prometheus-deployment.yaml
│   │       └── 12-secrets.yaml                 (render-substituted by install.sh)
│   ├── ha/
│   │   ├── README.md
│   │   └── raw/                     # 15 manifests: same + ingress + hpa + pdb,
│   │                               # pg/redis replaced with ExternalName Services
│   └── helm/
│       ├── README.md
│       └── agent-platform/          # 1 chart, 15 templates, 1 values + 2 overlays
│           ├── Chart.yaml
│           ├── values.yaml          # defaults (flavor: standalone)
│           ├── values-standalone.yaml
│           ├── values-ha.yaml
│           ├── templates/
│           │   ├── _helpers.tpl
│           │   ├── namespace.yaml
│           │   ├── backend.yaml     litellm.yaml            litellm-configmap.yaml
│           │   ├── postgres.yaml    postgres-external.yaml
│           │   ├── redis.yaml       redis-external.yaml
│           │   ├── frontend.yaml    prometheus.yaml
│           │   ├── ingress.yaml     hpa.yaml                pdb.yaml
│           │   └── secrets.yaml
│           └── README.md
│
└── release/
    ├── manifest.yaml                # metadata + checksums (read by install.sh)
    └── scripts/
        ├── install.sh               # end-to-end installer (see below)
        ├── uninstall.sh             # per-flavor teardown, --purge drops state
        └── verify.sh                # per-flavor smoke test
```

## Build & ship

```bash
make help                # list all 13 targets
make test                # lint + render both k8s flavors (no docker, no kubectl)
make package-manifests   # build dist/agent-platform-<ver>/manifests/*.tar
make package-images      # build dist/.../images/images.tar.gz (needs docker)
make package             # both + scripts + manifest.yaml → dist/agent-platform-<ver>.tar.gz
make clean               # rm -rf dist/ and /tmp/render
```

`make test` only needs `ruby` (system) and `make` — no `helm`, `kubectl`, or
`envsubst` required. The bundled `validate-yaml.rb` and `validate-helm.rb`
do all client-side checks.

## Install on a target machine

Extract a release tarball (or `git clone` and `make package`):

```bash
tar -xzf agent-platform-<ver>.tar.gz
cd agent-platform-<ver>
./scripts/install.sh --flavor=k8s-standalone     # or k8s-ha, dc-standalone, dc-distribution
```

`install.sh` auto-loads the image bundle (unless `--skip-image-load`),
renders templates from your `.env` (auto-generates one with random secrets
if missing — review before re-running on prod), and applies manifests.

`install.sh` flags:
- `--flavor=<dc-standalone|dc-distribution|k8s-standalone|k8s-ha>`
- `--env-file=<path>`        (default: searches `./.env`, `~/.agent-platform.env`)
- `--skip-image-load`        (skip `docker load`)
- `--arch=<os/arch>`         (default `linux/amd64`)

For k8s-ha, you also need to set `PG_HOST` and `REDIS_HOST` in your `.env`
to your managed endpoints — install.sh validates this.

## Quick recipes

### Local dev (dc-standalone)

```bash
cd docker-compose/standalone
./start.sh                       # auto-generates .env, brings up the stack
# start.sh prints the LITELLM_MASTER_KEY and the backend env vars you need
```

### Production-ish k8s

```bash
# 1) Write your env (or copy common/env.example)
cp common/env.example .env
./common/scripts/generate-secrets.sh .env        # fill random secrets
# 2) Edit .env: set BACKEND_REPLICAS=3, LITELLM_REPLICAS=3, PG_HOST=..., REDIS_HOST=...
# 3) Render + apply
bash common/scripts/render-templates.sh --src=k8s/ha/raw --dst=build --env-file=.env
kubectl apply -f build/
```

### Helm install

```bash
helm install agent-platform k8s/helm/agent-platform/ \
  -f k8s/helm/agent-platform/values.yaml \
  -f k8s/helm/agent-platform/values-ha.yaml \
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
| 4 deployment flavors (raw manifests) | ✅ all 13+15+2 compose files done |
| Helm chart (15 templates) | ✅ client-side lint green |
| `common/` shared config + 7 scripts | ✅ no external deps (pure shell / ruby) |
| `release/scripts/{install,uninstall,verify}.sh` | ✅ end-to-end logic done |
| `Makefile` (13 targets) | ✅ `make test` / `lint` / `package-manifests` green |
| `make package` (full release tarball) | ⚠️ `package-images` needs a docker host (broken on this orbstack+arm64 host) |
| Server-side `helm template --validate` | ⚠️ helm not installed locally; CI should run this |
| End-to-end `kubectl apply` against a real cluster | ⚠️ no cluster available locally |

See [CHANGELOG.md](CHANGELOG.md) for the full per-session change log.