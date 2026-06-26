# docker-compose/

Two docker-compose-based deployment flavors for the agent platform. Both
target local-dev / single-node use.

| Flavor | Path | DB layout |
|---|---|---|
| `dc-standalone` | [standalone/](standalone/) | single shared postgres (control plane + litellm) + single redis |
| `dc-distribution` | [distribution/](distribution/) | separate `agent-postgres` + `agent-redis` for the control plane; `litellm/` provides its own `litellm-postgres` + `litellm-redis` + prometheus |

Both flavors bind-mount the same `litellm-config.yaml` and `prometheus.yml` from
[`../../common/`](../common/) (single source of truth).

## Quick start

```bash
# dc-standalone
cd standalone
./start.sh          # auto-generates .env (master key) + brings it up

# dc-distribution
cd distribution
docker compose up -d
cd litellm
./start.sh
```

`./start.sh` is the canonical launcher: `up` / `down` / `nuke`. It also prints the
master key + the exact env-var line to point the Go backend at the running stack.

## Variables

Secrets live in a per-flavor `.env` (gitignored). The full template is at
[`../common/env.example`](../common/env.example); `start.sh` will generate one
from `openssl rand` if missing.

## What goes here next

Concrete compose files (the ones already here) are the source of truth for
local-dev. Production moves to `../k8s/`.
