# k8s/standalone/

Single-replica k8s deployment with self-contained Postgres + Redis
StatefulSets. Suitable for dev, edge, or small clusters where you don't want
to provision a managed database.

The k8s flavor ships **its own self-contained Helm chart** under
[`manifests/helm/`](manifests/helm/) — `Chart.yaml` + 15 templates +
3 values files (`values.yaml` defaults, `values-standalone.yaml` overlay,
`values-ha.yaml` only kept for symmetry with the HA flavor).

## Layout

| File / Dir | Contents |
|---|---|
| `install.sh` | Renders chart with `values-standalone.yaml` overlay + `kubectl apply` + rollout wait + verify |
| `uninstall.sh` | `helm template … \| kubectl delete -f -` |
| `verify.sh` | Smoke test (rollout status + HTTP probes) |
| `manifest.yaml` | Release manifest (version + checksum placeholders) |
| `.env.example` | All env vars consumed by this flavor |
| `config/litellm-config.yaml` | Litellm runtime config (bundled into chart via `--set`) |
| `manifests/helm/` | Self-contained Helm chart for this flavor |
| `scripts/` | `preflight.sh` + `load-images.sh` + `generate-secrets.sh` (shared with other flavors) |

The chart itself (under `manifests/helm/`):

| File | Resource(s) |
|---|---|
| `Chart.yaml` | Chart metadata (`name: agent-platform`, version 0.0.1) |
| `values.yaml` | Defaults (flavor: standalone, in-cluster pg/redis) |
| `values-standalone.yaml` | Standalone overlay |
| `values-ha.yaml` | Reference only — equivalent to HA flavor's overlay |
| `templates/namespace.yaml` | `Namespace` (when `namespace.create=true`) |
| `templates/backend.yaml` | backend `Deployment` + `Service` |
| `templates/litellm.yaml` | litellm `Deployment` + `Service` |
| `templates/litellm-configmap.yaml` | litellm runtime config |
| `templates/postgres.yaml` | in-cluster pg `Service` + `StatefulSet` + init-cm (standalone only) |
| `templates/postgres-external.yaml` | external pg `Service` (HA only — disabled in standalone overlay) |
| `templates/redis.yaml` | in-cluster redis (standalone only) |
| `templates/redis-external.yaml` | external redis (HA only — disabled in standalone overlay) |
| `templates/frontend.yaml` | nginx frontend `Deployment` + `ConfigMap` + `Service` (NodePort 30080 default) |
| `templates/prometheus.yaml` | prometheus `Deployment` + `Service` + scrape-cm |
| `templates/ingress.yaml` | HA-only `Ingress` — disabled in standalone overlay |
| `templates/hpa.yaml` | HA-only `HorizontalPodAutoscaler` — disabled in standalone overlay |
| `templates/pdb.yaml` | HA-only `PodDisruptionBudget` — disabled in standalone overlay |
| `templates/secrets.yaml` | `Secret`s (postgres / litellm / backend) |
| `templates/_helpers.tpl` | label / selector helpers |

## Default env vars

| Variable | Default | Used by |
|---|---|---|
| `NAMESPACE` | `agent-platform` | all manifests |
| `BACKEND_IMAGE` | `quay.io/agent-platform-backend:v0.0.1-20260625` | backend Deployment |
| `LITELLM_IMAGE` | `quay.io/vmware-ai/litellm:v1.89.4` | litellm Deployment |
| `POSTGRES_IMAGE` | `quay.io/vmware-ai/postgres:16` | postgres StatefulSet |
| `REDIS_IMAGE` | `quay.io/vmware-ai/redis:7` | redis StatefulSet |
| `PROMETHEUS_IMAGE` | `quay.io/vmware-ai/prometheus:v3.5.4` | prometheus Deployment |
| `CONSOLE_IMAGE` | `quay.io/vmware-ai/agent-platform-console:latest` | frontend Deployment |
| `POSTGRES_STORAGE` | `8Gi` | postgres StatefulSet |
| `REDIS_STORAGE` | `4Gi` | redis StatefulSet |
| `POSTGRES_STORAGE_CLASS` / `REDIS_STORAGE_CLASS` | `""` (default provisioner) | 06/07 |
| `FRONTEND_SERVICE_TYPE` | `NodePort` | frontend Service |
| `FRONTEND_NODEPORT` | `30080` | frontend Service |
| `IMAGE_PULL_POLICY` | `IfNotPresent` | all deployments |

Secrets (must be set; install.sh generates safe defaults if missing):
`LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY`, `POSTGRES_USER`, `POSTGRES_PASSWORD`,
`POSTGRES_DB`, `ADMIN_BOOTSTRAP_PASSWORD`.

## Install

From a fresh clone (source-tree mode):

```bash
cd k8s/standalone
./install.sh
```

From a release tarball:

```bash
# The image bundle is a SIBLING of the flavor dir — extract it next to it.
tar -xzf "agent-platform-images-<ver>-<arch>.tar.gz"  # → ./agent-platform-images-<ver>-<arch>/
tar -xzf agent-platform-k8s-standalone-<ver>.tar.gz    # → ./agent-platform-k8s-standalone-<ver>/
cd agent-platform-k8s-standalone-<ver>
cp .env.example .env
$EDITOR .env        # set required secrets + IMAGE_* overrides if any
./install.sh
```

Direct helm (dev only — bypasses install.sh's preflight / image load / verify):

```bash
helm template agent-platform manifests/helm/ \
  -f manifests/helm/values.yaml \
  -f manifests/helm/values-standalone.yaml \
  --set secrets.litellmMasterKey=sk-... \
  --set secrets.litellmSaltKey=$(openssl rand -hex 16) \
  --set secrets.postgresPassword=$(openssl rand -hex 16) \
  --set secrets.backendAdminBootstrapPassword=$(openssl rand -hex 16) \
  --namespace agent-platform --create-namespace \
  | kubectl apply -f -
```