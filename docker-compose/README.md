# docker-compose/

Two docker-compose-based deployment flavors for the agent platform. Both
target local-dev / single-node use.

| Flavor | Path | DB layout |
|---|---|---|
| `dc-standalone` | [standalone/](standalone/) | single shared postgres (control plane + litellm) + single redis; UI + backend + litellm + prometheus + grafana all in one compose project |
| `dc-distribution` | [distribution/](distribution/) | two compose projects side-by-side: parent stack (`agent-postgres` + `agent-redis`) for the control plane; litellm substack (`litellm` + `litellm-postgres` + `litellm-redis` + `litellm-prometheus`) |

## Quick start

```bash
# dc-standalone
cd standalone
./install.sh               # auto-detects source-tree vs tarball mode; brings the stack up

# dc-distribution
cd distribution
./install.sh               # same — brings up parent + litellm substack
```

`./install.sh` is the canonical launcher: it generates `.env` from
`.env.example`, fills random secrets (`LITELLM_MASTER_KEY`,
`LITELLM_SALT_KEY`, `POSTGRES_PASSWORD`, `ADMIN_BOOTSTRAP_PASSWORD`,
`SECRETS_ENCRYPTION_KEY`), loads images, runs `docker compose up -d`, and
calls `./verify.sh`.

## Variables

Secrets live in a per-flavor `.env` (gitignored). The full template is at
`<flavor>/.env.example`; `install.sh` calls
[`../common/scripts/generate-secrets.sh`](../common/scripts/generate-secrets.sh)
to generate one if missing.

## What goes here next

Concrete compose files (the ones already here) are the source of truth for
local-dev. Production moves to [`../k8s/`](../k8s/).