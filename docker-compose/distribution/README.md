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
tar -xzf agent-platform-dc-distribution-<v>.tar.gz # → ./agent-platform-dc-distribution-<v>/
cd agent-platform-dc-distribution-<v>
cp .env.example .env                              # edit
./install.sh                                      # pulls the images from the registry
```

`install.sh` brings up both compose projects (`-p agent-platform` for the
parent, `-p agent-platform-litellm` for the litellm substack) and verifies.

This release ships **no** offline image bundle. For an air-gapped install,
export your own and leave it as a **sibling** of the flavor dir —
`install.sh` then `docker load`s `../agent-platform-images-*/images/images.tar.gz`
instead of pulling:

```bash
# 1. export on a host that can reach quay.io
#    (origin-images-list.txt is the canonical list of what to pull)
make package-images-amd64      # → dist/agent-platform-images-<ver>-amd64.tar.gz

# 2. extract it as a sibling of the flavor dir
tar -xzf "agent-platform-images-<ver>-amd64.tar.gz"

# 3. install
./install.sh
#    or, if the bundle lives elsewhere:
./install.sh --images=/path/to/images/images.tar.gz
```

See the root
[README's offline section](../../README.md#offline-install-build-your-own-image-bundle)
for the full export procedure.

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
- The two compose projects publish **different** host ports, because both
  run on the same host: the parent stack uses `5432` (postgres) + `6379`
  (redis), the litellm substack uses `5433` (postgres) + `6380` (redis) +
  `4000` (litellm) + `9090` (prometheus).
- Image refs resolve as `${IMAGE_REGISTRY}/${X_IMAGE}` in **both** stacks,
  so changing `IMAGE_REGISTRY` in `.env` moves every image to another
  registry at once. The defaults match `origin-images-list.txt` — the
  canonical list `make package-images` builds the offline bundle from, so
  an air-gapped install finds every image it needs in that bundle.