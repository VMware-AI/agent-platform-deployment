# k8s/ha/

High-availability k8s deployment. Backend and litellm run with multiple
replicas + HPA + PDB + Ingress. Postgres and Redis are **external** (managed
RDS / ElastiCache / etc.) — the chart declares `ExternalName` Services
pointing at your managed endpoints.

The k8s flavor ships **its own self-contained Helm chart** under
[`manifests/helm/`](manifests/helm/) — `Chart.yaml` + 15 templates +
3 values files (`values.yaml` defaults, `values-ha.yaml` overlay,
`values-standalone.yaml` only kept for symmetry with the standalone flavor).

## Layout

| File / Dir | Contents |
|---|---|
| `install.sh` | Renders chart with `values-ha.yaml` overlay + `kubectl apply` + rollout wait + verify |
| `uninstall.sh` | `helm template … \| kubectl delete -f -` |
| `verify.sh` | Smoke test (rollout status + HTTP probes + ingress reach) |
| `manifest.yaml` | Release manifest (version + checksum placeholders) |
| `.env.example` | All env vars consumed by this flavor |
| `config/litellm-config.yaml` | Litellm runtime config (bundled into chart via `--set`) |
| `manifests/helm/` | Self-contained Helm chart for this flavor |
| `scripts/` | `preflight.sh` + `load-images.sh` + `generate-secrets.sh` (shared with other flavors) |

The chart itself (under `manifests/helm/`):

| File | Resource(s) |
|---|---|
| `Chart.yaml` | Chart metadata (`name: agent-platform`, version 0.0.1) |
| `values.yaml` | Defaults (flavor: standalone — HA overlay switches to external pg/redis) |
| `values-ha.yaml` | HA overlay (external pg/redis + HPA/PDB/Ingress enabled) |
| `values-standalone.yaml` | Reference only — equivalent to standalone flavor's overlay |
| `templates/namespace.yaml` | `Namespace` (when `namespace.create=true`) |
| `templates/backend.yaml` | backend `Deployment` (rolling, anti-affinity) + `Service` |
| `templates/litellm.yaml` | litellm `Deployment` (rolling, anti-affinity) + `Service` |
| `templates/litellm-configmap.yaml` | litellm runtime config |
| `templates/postgres.yaml` | in-cluster pg — disabled in HA overlay |
| `templates/postgres-external.yaml` | external pg `Service` (`ExternalName` → `${PG_HOST}`) |
| `templates/redis.yaml` | in-cluster redis — disabled in HA overlay |
| `templates/redis-external.yaml` | external redis `Service` (`ExternalName` → `${REDIS_HOST}`) |
| `templates/frontend.yaml` | nginx frontend `Deployment` + `ConfigMap` + `Service` (ClusterIP) |
| `templates/prometheus.yaml` | prometheus `Deployment` + `Service` + scrape-cm |
| `templates/ingress.yaml` | `Ingress` (frontend on `${INGRESS_HOST}`) |
| `templates/hpa.yaml` | `HorizontalPodAutoscaler` (backend + litellm) |
| `templates/pdb.yaml` | `PodDisruptionBudget` (backend + litellm) |
| `templates/secrets.yaml` | `Secret`s (postgres / litellm / backend) |
| `templates/_helpers.tpl` | label / selector helpers |

## Required env vars

| Variable | Default | Purpose |
|---|---|---|
| `NAMESPACE` | `agent-platform` | all manifests |
| `BACKEND_IMAGE` | `quay.io/agent-platform-backend:v0.0.1-20260625` | backend Deployment |
| `LITELLM_IMAGE` | `quay.io/vmware-ai/litellm:v1.89.4` | litellm Deployment |
| `PROMETHEUS_IMAGE` | `quay.io/vmware-ai/prometheus:v3.5.4` | prometheus Deployment |
| `CONSOLE_IMAGE` | `quay.io/vmware-ai/agent-platform-console:latest` | frontend Deployment |
| `BACKEND_REPLICAS` | `3` | minReplicas for backend HPA + initial replicas |
| `BACKEND_MAX_REPLICAS` | `10` | maxReplicas for backend HPA |
| `LITELLM_REPLICAS` | `3` | same for litellm |
| `LITELLM_MAX_REPLICAS` | `10` | |
| `FRONTEND_REPLICAS` | `2` | frontend replicas |
| `HPA_CPU_TARGET` | `70` | CPU utilization target (%) |
| `PDB_BACKEND_MIN` | `2` | minAvailable for backend PDB |
| `PDB_LITELLM_MIN` | `2` | minAvailable for litellm PDB |
| `INGRESS_CLASS` | `nginx` | Ingress `ingressClassName` |
| `INGRESS_HOST` | `agent-platform.local` | public hostname |
| `IMAGE_PULL_POLICY` | `IfNotPresent` | all deployments |
| `PG_HOST` | **(required)** | external postgres endpoint |
| `PG_PORT` | `5432` | |
| `REDIS_HOST` | **(required)** | external redis endpoint |
| `REDIS_PORT` | `6379` | |

Secrets (required): `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB`,
`LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY`, `ADMIN_BOOTSTRAP_PASSWORD`.

## Install

From a fresh clone (source-tree mode):

```bash
cd k8s/ha
./install.sh
```

From a release tarball:

```bash
tar -xzf agent-platform-k8s-ha-<ver>.tar.gz            # → ./agent-platform-k8s-ha-<ver>/
cd agent-platform-k8s-ha-<ver>
cp .env.example .env
$EDITOR .env        # MUST set PG_HOST, REDIS_HOST, INGRESS_HOST + secrets
./install.sh         # pulls the images from the registry
```

This release ships **no** offline image bundle — `install.sh` pulls every
image from `quay.io`, so the target host needs registry access. For an
air-gapped install, export your own bundle and leave it as a **sibling** of
this dir — see [Offline install](#offline-install) below.

### Offline install

```bash
# 1. export the images on a host that can reach quay.io.
#    origin-images-list.txt is the canonical list of what to pull.
make package-images-amd64      # → dist/agent-platform-images-<ver>-amd64.tar.gz
make package-images-arm64      # → …-arm64.tar.gz (match the target's arch)

# 2. bring it to the target host and extract it as a SIBLING of the flavor dir
tar -xzf "agent-platform-images-<ver>-amd64.tar.gz"   # → ./agent-platform-images-<ver>-amd64/

# 3. install — install.sh finds the sibling bundle and does docker load
cd agent-platform-k8s-ha-<ver>
cp .env.example .env
$EDITOR .env
./install.sh
#    or, if the bundle lives elsewhere:
./install.sh --images=/path/to/images/images.tar.gz
```

The bundle holds every image the chart references — LiteLLM, the backend,
the console, postgres, redis, prometheus, grafana, the OTel collector and
marketplace-api — as one `images/images.tar.gz` plus a `SHA256SUMS`
sidecar. The authoritative list is
[`origin-images-list.txt`](../../origin-images-list.txt); for a manual
export (no Makefile) see the root
[README's offline section](../../README.md#offline-install-build-your-own-image-bundle).

Direct helm (dev only — bypasses install.sh's preflight / image load / verify):

```bash
helm template agent-platform manifests/helm/ \
  -f manifests/helm/values.yaml \
  -f manifests/helm/values-ha.yaml \
  --set postgres.external.host=my-pg.cluster-abc.us-east-1.rds.amazonaws.com \
  --set redis.external.host=my-redis.xxxxx.use1.cache.amazonaws.com \
  --set secrets.litellmMasterKey=sk-... \
  --set secrets.litellmSaltKey=$(openssl rand -hex 16) \
  --set secrets.postgresUsername=agentplatform_user \
  --set secrets.postgresPassword=$(openssl rand -hex 16) \
  --set secrets.postgresDatabase=agentplatform \
  --set secrets.backendAdminBootstrapPassword=$(openssl rand -hex 16) \
  --namespace agent-platform --create-namespace \
  | kubectl apply -f -
```