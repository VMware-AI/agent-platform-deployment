# k8s/ha/

High-availability k8s deployment. Backend and litellm run with multiple
replicas + HPA + PDB + Ingress. Postgres and Redis are **external** (managed
RDS / ElastiCache / etc.) — the manifests only declare `ExternalName`
Services pointing at your managed endpoints.

Two representations of the same workload:

- [`raw/`](raw/) — envsubst-templated manifests.
- [`../helm/agent-platform/values-ha.yaml`](../helm/agent-platform/values-ha.yaml)
  — equivalent Helm values file.

## Layout

| File | Resource(s) |
|---|---|
| `00-namespace.yaml` | `Namespace` |
| `01-backend-deployment.yaml` | `Deployment` (rolling, anti-affinity, replicas=${BACKEND_REPLICAS}) |
| `02-backend-service.yaml` | `Service` (ClusterIP) |
| `03-litellm-deployment.yaml` | `Deployment` (rolling, anti-affinity, replicas=${LITELLM_REPLICAS}) |
| `04-litellm-service.yaml` | `Service` (ClusterIP) |
| `05-litellm-configmap.yaml` | `ConfigMap` (litellm config placeholder) |
| `06-external-postgres-service.yaml` | `Service` (`ExternalName` → `${PG_HOST}`) |
| `07-external-redis-service.yaml` | `Service` (`ExternalName` → `${REDIS_HOST}`) |
| `08-frontend.yaml` | `Deployment` + `Service` (frontend, ClusterIP) |
| `09-frontend-configmap.yaml` | `ConfigMap` (nginx config) |
| `10-prometheus.yaml` | `Deployment` + `Service` + `ConfigMap` |
| `11-ingress.yaml` | `Ingress` (frontend on `${INGRESS_HOST}`) |
| `12-hpa.yaml` | `HorizontalPodAutoscaler` (backend, litellm) |
| `13-pdb.yaml` | `PodDisruptionBudget` (backend, litellm) |
| `14-secrets.yaml` | `Secret` (postgres / litellm / backend) — render-substituted by install.sh |

## Required env vars

| Variable | Default | Purpose |
|---|---|---|
| `NAMESPACE` | `agent-platform` | all manifests |
| `BACKEND_IMAGE` | `quay.io/agent-platform-backend:v0.0.1-20260625` | 01 |
| `LITELLM_IMAGE` | `quay.io/vmware-ai/litellm:v1.89.4` | 03 |
| `PROMETHEUS_IMAGE` | `quay.io/vmware-ai/prometheus:v3.5.4` | 10 |
| `FRONTEND_IMAGE` | `quay.io/vmware-ai/agent-platform-frontend:v0.0.1-20260625` | 08 |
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

```bash
cat > .env <<'EOF'
NAMESPACE=agent-platform
PG_HOST=my-pg.cluster-abc.us-east-1.rds.amazonaws.com
REDIS_HOST=my-redis.xxxxx.use1.cache.amazonaws.com
LITELLM_MASTER_KEY=sk-...
LITELLM_SALT_KEY=$(openssl rand -hex 16)
POSTGRES_USER=agentplatform_user
POSTGRES_PASSWORD=$(openssl rand -hex 16)
POSTGRES_DB=agentplatform
ADMIN_BOOTSTRAP_PASSWORD=$(openssl rand -hex 16)
EOF

bash common/scripts/render-templates.sh \
  --src=k8s/ha/raw --dst=build \
  --env-file=.env
kubectl apply -f build/
```