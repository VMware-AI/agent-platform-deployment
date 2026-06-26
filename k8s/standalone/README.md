# k8s/standalone/

Single-replica k8s deployment with self-contained Postgres + Redis
StatefulSets. Suitable for dev, edge, or small clusters where you don't want
to provision a managed database.

Two representations of the same workload:

- [`raw/`](raw/) — envsubst-templated manifests (`kubectl apply -f raw/`
  after rendering via `common/scripts/render-templates.sh`).
- [`../helm/agent-platform/values-standalone.yaml`](../helm/agent-platform/values-standalone.yaml)
  — equivalent Helm values file.

## Layout

| File | Resource(s) |
|---|---|
| `00-namespace.yaml` | `Namespace` |
| `01-backend-deployment.yaml` | `Deployment` (backend, replicas=1) |
| `02-backend-service.yaml` | `Service` (ClusterIP) |
| `03-litellm-deployment.yaml` | `Deployment` (litellm, replicas=1) |
| `04-litellm-service.yaml` | `Service` (ClusterIP) |
| `05-litellm-configmap.yaml` | `ConfigMap` (litellm config placeholder; install.sh populates from `common/litellm-config.yaml`) |
| `06-postgres-statefulset.yaml` | `Service` (headless) + `StatefulSet` + `ConfigMap` (init-db) |
| `07-redis-statefulset.yaml` | `Service` (headless) + `StatefulSet` |
| `08-frontend-deployment.yaml` | `Deployment` (nginx, replicas=1) |
| `09-frontend-service.yaml` | `Service` (NodePort 30080 default) |
| `10-frontend-configmap.yaml` | `ConfigMap` (nginx config: SPA + `/api/` → backend, `/litellm/` → litellm) |
| `11-prometheus-deployment.yaml` | `Service` + `ConfigMap` + `Deployment` |
| `12-secrets.yaml` | `Secret` (postgres / litellm / backend) — render-substituted by install.sh |

## Default env vars

| Variable | Default | Used by |
|---|---|---|
| `NAMESPACE` | `agent-platform` | all manifests |
| `BACKEND_IMAGE` | `quay.io/agent-platform-backend:v0.0.1-20260625` | 01 |
| `LITELLM_IMAGE` | `quay.io/vmware-ai/litellm:v1.89.4` | 03 |
| `POSTGRES_IMAGE` | `quay.io/vmware-ai/postgres:16` | 06 |
| `REDIS_IMAGE` | `quay.io/vmware-ai/redis:7` | 07 |
| `PROMETHEUS_IMAGE` | `quay.io/vmware-ai/prometheus:v3.5.4` | 11 |
| `FRONTEND_IMAGE` | `quay.io/vmware-ai/agent-platform-frontend:v0.0.1-20260625` | 08 |
| `POSTGRES_STORAGE` | `8Gi` | 06 |
| `REDIS_STORAGE` | `4Gi` | 07 |
| `POSTGRES_STORAGE_CLASS` / `REDIS_STORAGE_CLASS` | `""` (default provisioner) | 06/07 |
| `FRONTEND_SERVICE_TYPE` | `NodePort` | 09 |
| `FRONTEND_NODEPORT` | `30080` | 09 |
| `IMAGE_PULL_POLICY` | `IfNotPresent` | all deployments |

Secrets (must be set; install.sh generates safe defaults if missing):
`LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY`, `POSTGRES_USER`, `POSTGRES_PASSWORD`,
`POSTGRES_DB`, `ADMIN_BOOTSTRAP_PASSWORD`.

## Install

```bash
cd k8s/standalone/raw
bash ../../../common/scripts/render-templates.sh \
  --src=. --dst=build \
  --env-file=../../../../common/env.example    # or your real .env
kubectl apply -f build/
```

Or use `release/scripts/install.sh --flavor=k8s-standalone` which handles
rendering + image loading + secret generation automatically.