# k8s/

Kubernetes deployment artifacts for the agent platform. Two flavors, two
representations.

## Flavors

| Flavor | Path | DB | Replicas | Notes |
|---|---|---|---|---|
| `k8s-standalone` | [standalone/](standalone/) | self-contained StatefulSet (PG + Redis) | 1 | small clusters / dev / edge |
| `k8s-ha`         | [ha/](ha/)                   | external managed PG / Redis (via `externalName` Service) | ≥2 | production HA |

## Representations

Each flavor ships in two parallel forms:

### `raw/` — minimal envsubst-templated YAML

[`standalone/raw/`](standalone/raw/) and [`ha/raw/`](ha/raw/) hold plain
Kubernetes manifests. Every variable (image tag, replica count, secret value,
ingress class, …) is expressed as `${VAR}` or `${VAR:-default}`. At install
time, [`../../common/scripts/render-templates.sh`](../../common/scripts/render-templates.sh)
runs `envsubst` against the operator's `.env` and the result is fed straight to
`kubectl apply`.

**Use this when**:
- you want to read every line of what's getting applied,
- you have one environment,
- you don't need CI-driven templating.

### `helm/` — single chart with values files

[`helm/agent-platform/`](helm/agent-platform/) is one Helm chart that
parameterises both flavors via [`values-standalone.yaml`](helm/agent-platform/values-standalone.yaml)
and [`values-ha.yaml`](helm/agent-platform/values-ha.yaml).

**Use this when**:
- you have multiple environments (dev / staging / prod),
- you want a CI/CD pipeline to drive installs,
- you want `helm diff` / `helm rollback` / release history.

The two representations are kept in sync manually until templates are filled in.

## Image references

Every manifest uses `${BACKEND_IMAGE:-quay.io/agent-platform-backend:v0.0.1-20260625}`
and `${LITELLM_IMAGE:-quay.io/vmware-ai/litellm:v1.89.4}` so an air-gapped
target can override them with `.env` or `helm --set`.

## TODO

- [ ] Fill in concrete manifests under `standalone/raw/` and `ha/raw/`.
- [ ] Fill in concrete templates under `helm/agent-platform/templates/`.
- [ ] Pin image digests (`@sha256:...`) in `common/docker-tags.txt`.
- [ ] Decide ingress class default (`nginx` is set as the env-var default).