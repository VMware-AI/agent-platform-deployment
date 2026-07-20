# dc-distribution — local multi-service dev stack

This is the **distribution** flavor of docker-compose: the platform is split
into TWO compose projects that run side-by-side.

| Project | Compose file | What it runs |
|---|---|---|
| Parent stack | `manifests/docker-compose.yml` | `agent-postgres` + `agent-redis` for the Go control plane |
| Litellm substack | `manifests/litellm/docker-compose.yml` | `litellm` + `litellm-postgres` + `litellm-redis` + `litellm-prometheus` |

The Go backend itself runs **outside compose** (in `agent-platform-backend/`
via `make run`), pointed at the parent + litellm stacks.

## Install (release tarball)

```bash
tar -xzf agent-platform-images-<v>.tar.gz         # → ./images/
tar -xzf agent-platform-dc-distribution-<v>.tar.gz # → ./dc-distribution/
cd dc-distribution
cp .env.example .env                              # edit
./install.sh
```

`install.sh` brings up both compose projects (`-p agent-platform` for the
parent, `-p agent-platform-litellm` for the litellm substack), loads images
from `../images/images.tar.gz`, and verifies.

## Dev (source tree)

```bash
cd docker-compose/distribution
./install.sh
# (same script — auto-detects source-tree mode and pulls from the registry)
```

## Uninstall

```bash
cd dc-distribution
./uninstall.sh --purge    # --purge also wipes the pg volume
```

## Notes

- The parent stack hardcodes dev creds (`agentplatform_user` /
  `agentplatform_passwd` / `agentplatform`); not parameterized.
- For shared/prod use, pin the litellm image **digest** and exclude the
  poisoned 1.82.7 / 1.82.8 releases.
- Single local instance needs no redis — kept on for parity with multi-node.