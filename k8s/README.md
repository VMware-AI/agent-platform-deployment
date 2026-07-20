# k8s/

Kubernetes deployment artifacts for the agent platform. Two flavors, each
self-contained.

## Flavors

| Flavor | Path | DB | Replicas | Notes |
|---|---|---|---|---|
| `k8s-standalone` | [standalone/](standalone/) | self-contained StatefulSet (PG + Redis) | 1 | small clusters / dev / edge |
| `k8s-ha`         | [ha/](ha/)                   | external managed PG / Redis (via `externalName` Service) | ≥2 | production HA |

Each flavor owns a **complete Helm chart** under its own `manifests/helm/`
directory. The chart is the single source of truth for the workload; the
`install.sh` script in each flavor just renders it (`helm template`),
applies it (`kubectl apply`), waits for rollouts, and runs the smoke test.

See [`standalone/manifests/helm/README.md`](standalone/manifests/helm/README.md)
or [`ha/manifests/helm/README.md`](ha/manifests/helm/README.md) for the
template inventory and required `--set` secrets.

## Image references

Every chart value defaults to a versioned image tag (`BACKEND_IMAGE`,
`LITELLM_IMAGE`, `POSTGRES_IMAGE`, `REDIS_IMAGE`, `PROMETHEUS_IMAGE`,
`CONSOLE_IMAGE`, `GRAFANA_IMAGE`). Override via `.env` or `helm --set` for
air-gapped targets / private registries.

## Status

- 2 flavors with self-contained charts ✅
- Each chart: 15 templates, 3 values files (`values.yaml` defaults +
  flavor overlay + sibling-flavor overlay kept for reference) ✅
- Client-side lint green ✅
- `make render-standalone` / `make render-ha` produce clean manifests ✅