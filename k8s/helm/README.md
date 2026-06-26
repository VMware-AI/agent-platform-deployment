# k8s/helm/

Single Helm chart that parameterises both `k8s-standalone` and `k8s-ha` via
values files. Kept in parallel with [`../standalone/raw/`](../standalone/raw/)
and [`../ha/raw/`](../ha/raw/) — the two representations target the same
end-state but are not auto-synced.

## Layout

- [`agent-platform/`](agent-platform/) — the chart (Chart.yaml + values + templates/).

## Install

```bash
# standalone
helm install agent-platform k8s/helm/agent-platform/ \
  -f k8s/helm/agent-platform/values-standalone.yaml \
  --namespace agent-platform --create-namespace

# ha
helm install agent-platform k8s/helm/agent-platform/ \
  -f k8s/helm/agent-platform/values-ha.yaml \
  --set postgres.external.host=my-pg.example.com \
  --set redis.external.host=my-redis.example.com \
  --namespace agent-platform --create-namespace
```

See [`agent-platform/README.md`](agent-platform/README.md) for the template
inventory and required `--set` secrets.