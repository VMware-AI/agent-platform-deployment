# agent-platform — Helm chart

One chart, two flavors via values files (and a `flavor: standalone|ha` toggle
that gates HA-only resources).

## Install

```bash
helm install agent-platform . \
  -f values.yaml -f values-standalone.yaml

helm install agent-platform . \
  -f values.yaml -f values-ha.yaml \
  --set postgres.external.host=my-pg.example.com \
  --set redis.external.host=my-redis.example.com \
  --set secrets.litellmMasterKey=sk-... \
  --set secrets.litellmSaltKey=$(openssl rand -hex 16) \
  --set secrets.postgresUsername=agentplatform_user \
  --set secrets.postgresPassword=$(openssl rand -hex 16) \
  --set secrets.postgresDatabase=agentplatform \
  --set secrets.backendAdminBootstrapPassword=$(openssl rand -hex 16)
```

## Templates

| File | Renders |
|---|---|
| `_helpers.tpl` | label/selector helpers |
| `namespace.yaml` | `Namespace` (when `namespace.create=true`) |
| `backend.yaml` | backend `Deployment` + `Service` |
| `litellm.yaml` | litellm `Deployment` + `Service` |
| `litellm-configmap.yaml` | litellm runtime config |
| `postgres.yaml` | self-contained pg `Service`+`StatefulSet`+init-cm (standalone only) |
| `postgres-external.yaml` | external pg `Service` (HA only) |
| `redis.yaml` | self-contained redis (standalone only) |
| `redis-external.yaml` | external redis (HA only) |
| `frontend.yaml` | nginx frontend `Deployment`+`ConfigMap`+`Service` |
| `prometheus.yaml` | prometheus `Deployment`+`Service`+scrape-cm |
| `ingress.yaml` | HA-only `Ingress` |
| `hpa.yaml` | HA-only `HorizontalPodAutoscaler` (backend + litellm) |
| `pdb.yaml` | HA-only `PodDisruptionBudget` (backend + litellm) |
| `secrets.yaml` | `Secret`s (postgres / litellm / backend) |

## Required secrets (helm --set)

- `secrets.postgresUsername`
- `secrets.postgresPassword`
- `secrets.postgresDatabase`
- `secrets.litellmMasterKey`
- `secrets.litellmSaltKey`
- `secrets.backendAdminBootstrapPassword`

## Status

Templates authored; client-side shellcheck + helm template render pass
green (`make lint` + `make render-standalone`).
Server-side validation (`helm template --validate`) runs in CI.