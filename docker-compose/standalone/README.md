# Local agent-platform stack — UI + backend + litellm + DB (one-box)

The `dc-standalone` flavor brings up **the whole stack on one host**:

| Component | Image | Host port | In-network |
|---|---|---|---|
| **agent-platform-console** (UI) | `quay.io/vmware-ai/agent-platform-console:latest` | `${CONSOLE_HTTPS_PORT:-443}` (HTTPS) + `${CONSOLE_HTTP_PORT:-80}` (HTTP→HTTPS redirect) | `console:443` |
| **agent-platform-backend** (control plane) | `quay.io/vmware-ai/agent-platform-backend:latest` | `${BACKEND_PORT:-8080}` | `backend:8080` |
| LiteLLM (data plane) | `quay.io/vmware-ai/litellm:v1.89.4` | `4000` | `litellm:4000` |
| Postgres (shared) | `quay.io/vmware-ai/postgres:16` | `5433` | `postgres:5432` |
| Redis | `quay.io/vmware-ai/redis:7` | `6379` | `redis:6379` |
| Prometheus (litellm scrape, Bearer auth) | `quay.io/vmware-ai/prometheus:v3.5.4` | `9090` | `litellm-prometheus:9090` |
| **Grafana** (auto-provisioned LiteLLM dashboard) | `quay.io/vmware-ai/grafana:10.4.0` | `3000` | `grafana:3000` |
| **OTel collector** (requestlog ingest — drops spans onto shared jsonl the backend tails) | `quay.io/vmware-ai/opentelemetry-collector-contrib:0.110.0` | `4317` (gRPC) + `4318` (HTTP) — loopback only | `otel-collector:4317/4318` |
| **marketplace-api** (agent 包仓库 + 技能仓库) | `quay.io/vmware-ai/agent-marketplace-api:latest` | `${MARKETPLACE_PORT:-8443}` (HTTPS) | `marketplace-api:8443` |

Backend pushes models/keys to litellm via the admin API (`/model/new`,
`/key/generate`) — so the gateway config stays minimal (master key + DB) and
the real gateway-integration code is what gets exercised end-to-end.

Grafana comes pre-provisioned with the LiteLLM dashboard + a Prometheus
datasource pointing at `litellm-prometheus:9090`. Login at
`http://${EXTERNAL_IP}:3000` (default `admin`/`admin`).

The console is nginx + a static SPA. It proxies `/query` (and any other
backend-relative path) to `BACKEND_BASE_URL`. In this compose network that URL
is `http://backend:8080` (the service name) — *not* `127.0.0.1`, which inside
a container resolves to the container itself and would 502.

**marketplace-api** (from `agent-marketplace-packages`) serves the agent
package catalog, the skill zips, and the per-package `config/schema.json`
contract. The backend syncs the catalog into `agent_marketplace_templates`
and proxies skill upload/download + the schema through to the console; agent
VMs run `agentpkg login --server $MARKETPLACE_API_BASE_URL` against it to
install their agent packages. Because of that second consumer,
`MARKETPLACE_API_BASE_URL` must be reachable from the **agent VMs** too — not
just from the backend container.

## 1. Quick start

```bash
cd docker-compose/standalone
./install.sh               # auto-detects layout; brings the stack up

./install.sh down          # stop, keep volumes
./install.sh status        # show container state
./uninstall.sh             # stop + wipe volumes (was: install.sh clean)
./uninstall.sh --purge     # + remove images + delete .env / certs/ / prometheus.yml (bundle dir preserved)
```

The same `install.sh` works for both layouts:

| Layout | Trigger | Image source |
|---|---|---|
| **Source tree** (this dir) | `git clone … && cd docker-compose/standalone && ./install.sh` | `docker compose pull` (registry) |
| **Release tarball** | `tar -xzf agent-platform-dc-standalone-<v>.tar.gz && cd … && ./install.sh` | `docker compose pull` (registry), or `docker load` from a self-built sibling bundle |

> **This release publishes no offline image bundle** — the default install
> pulls every image from `quay.io`, so the target host needs registry access.
> For an air-gapped install, export your own bundle (see
> [Offline install](#offline-install-air-gapped) below) and leave it as a
> **sibling** of this dir: `install.sh` then `docker load`s
> `../agent-platform-images-*/images/images.tar.gz` instead of pulling.

First run:
- `install.sh` generates `.env` from `.env.example`. **`EXTERNAL_IP` is
  required** — install.sh refuses to start with an empty value, `0.0.0.0`,
  `localhost`, or any `127.x.x.x`/`::1` (loopback). Set it to a real server
  IP before running. (in this same dir)
  with random `LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY`, `POSTGRES_PASSWORD`,
  `ADMIN_BOOTSTRAP_PASSWORD`, `MARKETPLACE_API_PASSWORD`.
- `install.sh` generates `SECRETS_ENCRYPTION_KEY` (32-byte hex) into
  `.secrets_encryption_key` *and* `.env`. **Back this up** — losing the key
  strands every encrypted credential in `platform_secrets`.
  The backend's `DATABASE_URL` / `REDIS_URL` are derived automatically — they
  use the in-network service names (`postgres:5432`, `redis:6379`), not
  `127.0.0.1` (which inside a container resolves to the container itself and
  would miss the host's services).
- `install.sh` fills `MARKETPLACE_API_BASE_URL` with
  `https://${EXTERNAL_IP}:${MARKETPLACE_PORT:-8443}` when it's empty. **This
  address is also stamped into the agent VMs** (as the `agentpkg login`
  server), so it must be reachable from the VM network — don't point it at a
  compose service name. Override it in `.env` if you have a DNS name.
- `install.sh` populates `manifests/marketplace/dist/` from the agent
  package source: the independent `agent-platform-marketplace-dist-<v>.tar.gz`
  bundle if the operator extracted it next to this directory, otherwise the
  empty-catalog seed shipped in `manifests/marketplace/seed/`. With the seed,
  the 「智能体市场」page is empty but everything else works.
- `MARKETPLACE_API_USERNAME` must not be empty. The upstream only compares the
  password, but the backend's marketplace client only attaches the Basic-Auth
  header when the username is non-empty — an empty value means no
  Authorization header at all → marketplace-api answers 401 → the catalog
  sync, the skills proxy and the config-schema proxy all fail silently. The
  compose file defaults it to `marketplace`; override it in `.env` only if you
  want a different label.

After it boots:
- **Console (UI, externally accessible)**: `https://<EXTERNAL_IP>[:${CONSOLE_HTTPS_PORT:-443}]/`
  — open in any browser that can reach the host
- Backend GraphQL: `http://localhost:${BACKEND_PORT:-8080}/query` (loopback only)
- Backend Playground: `http://localhost:${BACKEND_PORT:-8080}/` (loopback only)
- LiteLLM gateway: `http://localhost:4000` (loopback only)
- Marketplace (agent packages): `https://<EXTERNAL_IP>:${MARKETPLACE_PORT:-8443}/`
  (externally accessible — the agent VMs reach it too)
- Prometheus: `http://<EXTERNAL_IP>:9090/` (externally accessible)
- admin user: `admin` (password = `$ADMIN_BOOTSTRAP_PASSWORD`, or the binary's
  dev default + a forced first-login change, if blank)

> ⚠️ **First-time browser access** — if the browser is on a *different*
> machine than the server, you **must** add the URL you're using to
> `ALLOWED_ORIGINS` in `.env` before opening the console, or the backend
> will reject every `/query` request with a CORS error. The `install.sh`
> banner prints the exact line to add — copy it from there.
> See [dc-standalone-operations.md §3](../../docs/dc-standalone-operations.md) for the full procedure.

### Offline install (air-gapped)

The release ships **no** image bundle — you export the images yourself, from
a host that can reach `quay.io`:

```bash
# 1. export — origin-images-list.txt is the canonical list of what to pull
make package-images-amd64      # → dist/agent-platform-images-<ver>-amd64.tar.gz
make package-images-arm64      # → …-arm64.tar.gz (match the target's arch)
```

The bundle holds every image the compose file references — LiteLLM, the
backend, the console, postgres, redis, prometheus, grafana, the OTel
collector and marketplace-api — as one `images/images.tar.gz` plus a
`SHA256SUMS` sidecar. The authoritative list is
[`origin-images-list.txt`](../../origin-images-list.txt); for a manual
export (no Makefile) see the root
[README's offline section](../../README.md#offline-install-build-your-own-image-bundle).

```bash
# 2. bring it to the target host and extract it as a SIBLING of the flavor dir
tar -xzf "agent-platform-images-<ver>-amd64.tar.gz"   # → ./agent-platform-images-<ver>-amd64/

# 3. install — install.sh finds the sibling bundle and does docker load
cd agent-platform-dc-standalone-<ver>
cp .env.example .env
$EDITOR .env
./install.sh
#    or, if the bundle lives elsewhere:
./install.sh --images=/path/to/images/images.tar.gz
```

For health checks, log tails, config-update reload scope, uninstall, and
upgrade paths, see **[dc-standalone-operations.md](../../docs/dc-standalone-operations.md)**.

## Network topology

By default, only the **console**, **prometheus** and **marketplace-api** are
exposed to the host's external network — console is the entry point for
browsers, prometheus for monitoring/dashboards, marketplace-api because the
agent VMs pull their agent packages from it. Every other service is bound to
`127.0.0.1` (loopback only):

| Service | Bind | Reachable from |
|---|---|---|
| console (nginx + SPA + TLS, HTTPS on 443, HTTP→HTTPS redirect on 80) | `${EXTERNAL_IP:-0.0.0.0}:443` + `:80` | host external network + in-network `console` |
| litellm-prometheus | `${EXTERNAL_IP:-0.0.0.0}:9090` | host external network + in-network `litellm-prometheus` |
| marketplace-api (HTTPS, self-signed cert) | `${EXTERNAL_IP:-0.0.0.0}:${MARKETPLACE_PORT:-8443}` | host external network + **agent VMs** + in-network `marketplace-api` |
| backend (Go) | `127.0.0.1:${BACKEND_PORT}` | host loopback + in-network `backend` |
| litellm | `127.0.0.1:4000` | host loopback + in-network `litellm` |
| postgres | `127.0.0.1:5433` | host loopback + in-network `postgres` |
| redis | `127.0.0.1:6379` | host loopback + in-network `redis` |

Browser requests go through nginx (the console), which proxies `/query` to
the backend in-network — so the browser's HTTP path never touches the host
ports for backend / litellm / pg / redis directly. This means:

1. **No public-facing attack surface** for backend / litellm / pg / redis
2. **One ingress** to monitor / firewall / TLS-terminate: the console port
3. **`EXTERNAL_IP` controls the blast radius** — default in compose is `0.0.0.0`
   (binds all NICs) but `.env.example` ships it empty so install.sh refuses
   to start until you set a real IP. This is the host IP the console +
   Prometheus bind to. Override per-call by editing `.env`.

To allow the browser to call `/query` you need the URL you use to reach
the console to be in `ALLOWED_ORIGINS`. **`install.sh` auto-manages this**:
- If `ALLOWED_ORIGINS` is empty, it sets it to `https://${EXTERNAL_IP}`
  (the console always serves HTTPS; the default port 443 is omitted from
  the Origin header by browsers).
- If it's non-empty but missing that URL, it appends.
- Never overwrites your custom value.

So you usually don't need to set `ALLOWED_ORIGINS` by hand — install.sh
takes care of it.

## 2. End-to-end (via the UI)

The console and backend ship together, so you don't need to run a separate
Vite dev server for end-to-end testing. Just open the console URL above.

1. **模型路由 → 加上游**: name `minimax-chat`, model `openai/MiniMax-Text-01`,
   apiBase `https://api.minimaxi.com/v1`, apiKey `<your minimax key>`.
   → backend pushes it to litellm (`/model/new`).
2. **虚拟密钥 → 发放**: bind a user/agent → backend calls litellm
   `/key/generate`, returns the `sk-...` secret **once**.
3. **Call the gateway with that key** (this is what an agent does):
   ```bash
   curl -s http://localhost:4000/v1/chat/completions \
     -H "Authorization: Bearer <virtual-key-sk-...>" \
     -H "Content-Type: application/json" \
     -d '{"model":"minimax-chat","messages":[{"role":"user","content":"你好"}]}'
   ```
   A real minimax completion = the full path (UI → backend → litellm → minimax)
   works.

## 2.1. Request-log ingest

The **Request Log** page in the console (`/observability/requests`) is
populated by an end-to-end pipeline that lands spans from LiteLLM into
the `request_logs` table. Spans flow:

```
LiteLLM otel_v2 callback
  → otel-collector (file exporter)
    → manifests/shared-spans/requestlog-spans.jsonl
      → backend's requestlog file_ingest worker
        → request_logs table
```

The OTel collector + shared jsonl are auto-created by `install.sh` (the
config is rendered from `manifests/otel-collector/config.template.yaml`
on every `up`). Operators don't have to do anything — once the stack is
up, fire any chat-completion and within ~10s the row appears.

For the full operator guide (architecture, verification steps, tuning
knobs, troubleshooting), see
**[dc-standalone-operations.md §6.1](../../docs/dc-standalone-operations.md#61-request-log-ingest-litellm--otel--backend--request_logs)**.

## 2.2. Marketplace (agent packages + skills)

`marketplace-api` serves three things out of a `dist/` directory:

| What | Served from | Consumed by |
|---|---|---|
| agent package catalog + tarballs | `dist/index.json`, `dist/*.tar.gz` | backend syncs the catalog into `agent_marketplace_templates`; agent VMs pull the tarballs via `agentpkg install` |
| skill zips | `dist/skills/` (writable) | console 「技能管理」page uploads/downloads them (through the backend's proxy) |
| package config contract | `dist/config/<pkg>/schema.json` + `example.*` | console's 「智能体配置」wizard renders the form from it |

Two config knobs decide whether this is wired up:

- `MARKETPLACE_API_BASE_URL` — set on the backend. Empty → the backend logs
  `marketplace sync: disabled (MARKETPLACE_API_BASE_URL unset)` and the
  marketplace features are simply off. `install.sh` fills it with
  `https://${EXTERNAL_IP}:${MARKETPLACE_PORT:-8443}` when empty.
  **The same value is written into the agent VMs** (guestinfo
  `agentmgr.agent_marketplace_url`) so the VM's `agentpkg login --server`
  points at the same place. It must therefore be reachable from the VM
  network, not just from the backend container.
- `MARKETPLACE_API_PASSWORD` — generated on first run. It's the Basic Auth
  password for the marketplace API, and the same value goes into the agent
  VMs so they can authenticate.

TLS: `marketplace-api` reuses the console's certificate (`SSL_CERT_PATH` /
`SSL_KEY_PATH`), so the endpoint is self-signed by default. The backend skips
verification (`MARKETPLACE_API_INSECURE=true`); the VMs' `agentpkg login` uses
`--skip-cert-verify`. Swap in a CA-signed certificate and set
`MARKETPLACE_API_INSECURE=false` for production.

### Shipping the agent packages

The agent packages are ~441MB, so they ship as a **separate** bundle:

```bash
# on the build host
make package-marketplace-dist        # reads ../agent-marketplace-packages/dist
# → dist/agent-platform-marketplace-dist-<v>.tar.gz

# on the target host, next to the flavor tarball
tar -xzf agent-platform-marketplace-dist-<v>.tar.gz
tar -xzf agent-platform-dc-standalone-<v>.tar.gz
cd agent-platform-dc-standalone-<v> && ./install.sh up
```

`install.sh` looks for `../agent-platform-marketplace-dist-*/dist` and uses it
when present. Without it, the flavor still installs — with an empty catalog
(the 「智能体市场」page shows nothing).

#### Where install.sh looks for the bundle

First hit wins:

| # | Location | When |
|---|---|---|
| 1 | `--marketplace-dist=<dir>` | explicit — wins over everything |
| 2 | `MARKETPLACE_DIST_DIR` in `.env` | explicit, persistent |
| 3 | `<flavor-root>/../agent-platform-marketplace-dist-*/dist` | the release layout: the bundle extracted as a **sibling** of the flavor dir |
| 4 | `<repo-root>/agent-platform-marketplace-dist-*/dist` | source checkout: the bundle extracted at the repo root |
| 5 | `<repo-root>/dist/agent-platform-marketplace-dist-*/dist` | source checkout: the output of `make package-marketplace-dist` |

Locations 4 and 5 only apply in a source checkout (the marker is the repo's
`common/scripts/` dir). On a target host the release layout is what matters:
extract the bundle next to the flavor dir, or point at it explicitly.

`--marketplace-dist` accepts either the `dist/` dir (the one holding
`index.json`) or the bundle dir that contains it.

```bash
# the bundle lives somewhere else entirely
./install.sh up --marketplace-dist=/srv/agent-platform-marketplace-dist-0.2.0
```

## 3. Console dev mode (optional)

To iterate on the console source instead of running the published image, point
Vite at the running backend:

```bash
# In agent-platform-console/
VITE_GRAPHQL_URL=http://localhost:${BACKEND_PORT:-8080}/query npm run dev
```

## 4. Manual mode (no auto-generated secrets)

```bash
cp .env.example .env
# edit LITELLM_MASTER_KEY, ADMIN_BOOTSTRAP_PASSWORD, BACKEND_IMAGE, CONSOLE_IMAGE, etc.
docker compose up -d
curl -s http://localhost:4000/health/liveliness                       # → "I'm alive!"
curl -s http://localhost:${BACKEND_PORT:-8080}/                          # → backend playground
curl -sk https://localhost:${CONSOLE_HTTPS_PORT:-443}/                         # → console SPA
```

## TLS / HTTPS

This flavor **always serves the console over HTTPS** (`SSL_ENABLE` and
`SSL_REDIRECT` are hardcoded `true` in compose — no env knob). The console image
terminates TLS on `:443` and 301-redirects `:80` → `:443`.

**Cert files** are owned by `install.sh`:

- Default paths in `.env`:
  ```
  SSL_CERT_PATH=./certs/tls.crt
  SSL_KEY_PATH=./certs/tls.key
  ```
  (Both are **host-side** paths; compose bind-mounts each into the canonical
  container path `/etc/nginx/certs/tls.{crt,key}`. Override only if you want
  the certs to live elsewhere on the host.)
- On first run, if either file is missing, `install.sh` generates a
  **self-signed** cert for `EXTERNAL_IP` (SAN includes `IP:127.0.0.1` and
  `DNS:localhost` so `curl -k` from the host works for smoke tests). 365-day
  validity.
- **Browser warning on first visit** ("Not secure") is expected for self-signed;
  click *Advanced → Proceed*. To silence it permanently, replace the cert with
  your own (see below) and re-run `./install.sh up`.

**Replace with your own cert** (e.g. Let's Encrypt):

```bash
# Stop the stack, drop in your cert+key, bring it back up.
./install.sh down
cp /path/to/fullchain.pem ./certs/tls.crt
cp /path/to/privkey.pem   ./certs/tls.key
chmod 600 ./certs/tls.key
./install.sh up
```

(`install.sh` leaves existing files alone — it only generates when at least one
of `SSL_CERT_PATH` / `SSL_KEY_PATH` is missing.)

**Cert expiry**: self-signed expires in 365 days. Check remaining time with
`openssl x509 -checkend 2592000 -noout -in ./certs/tls.crt` (exit 0 = ≥30 days
left). To renew a self-signed cert, `rm ./certs/tls.*` and re-run
`./install.sh up` — note browsers will re-prompt to accept the new cert.

**Firewall**: make sure host ports **${CONSOLE_HTTPS_PORT}** (443) and
**${CONSOLE_HTTP_PORT}** (80) are open for browser / monitoring access. The
HTTPS port is the only HTTPS entry; 80 only serves the redirect.
Also open **${MARKETPLACE_PORT}** (8443) to the agent VM network — the VMs
pull their agent packages from it.

**Console ports are env vars**: `CONSOLE_HTTPS_PORT` (default 443) and
`CONSOLE_HTTP_PORT` (default 80) are the host ports for the console's two
listeners. The container always listens on 443/80. If 443 is taken on your
host — or you're not root and can't bind below 1024 — set
`CONSOLE_HTTPS_PORT=8443` in `.env`; the console's plain-HTTP entry then
redirects to that port too, and `install.sh` adds the matching origin to
`ALLOWED_ORIGINS`.

## Notes

- `minimax` is OpenAI-compatible → `openai/<model>` prefix. Confirm your exact
  model id + base URL from your minimax console.
- ⚠️ For shared/prod use, pin the litellm image **digest** and exclude the
  poisoned 1.82.7 / 1.82.8 releases (see `research/litellm-proxy-deployment-and-api.md`).
- Single local instance needs no redis (redis only syncs rate-limit state
  across replicas) — kept on for parity with multi-node flavors.
- **Console port**: the console image exposes nginx on `:443` (HTTPS) and
  `:80` (HTTP→HTTPS redirect). We map `${CONSOLE_HTTPS_PORT:-443}` to `:443`
  and `${CONSOLE_HTTP_PORT:-80}` to `:80` on the host. On Linux/macOS, ports
  below 1024 require root or `CAP_NET_BIND_SERVICE`; if you can't bind 443,
  set `CONSOLE_HTTPS_PORT=8443` in `.env` and visit `https://localhost:8443/`
  instead. (An older `.env` may carry `CONSOLE_PORT=80` — that name used to
  mean the plain-HTTP port and was never honoured; `install.sh` migrates it
  to `CONSOLE_HTTP_PORT` and says so.)
- **Backend env vars** (`LITELLM_RECONCILE_*`, `POOL_SYNC_*`, `DB_MAX_*`,
  `SECRETS_*`, etc.) are forwarded verbatim from `.env` if set; otherwise the
  binary's own defaults apply. See `.env.example` for the full list, and
  `agent-platform-backend/deploy/start_backend_docker.sh` for the canonical
  description of each variable.
- **Marketplace env vars** (`MARKETPLACE_API_*`) are forwarded the same way.
  The backend ignores them entirely when `MARKETPLACE_API_BASE_URL` is empty —
  the marketplace features are then off, and the console's marketplace /
  skill-management pages report "not configured".
- The `start_backend_docker.sh` (backend) and `start_console_docker.sh`
  (console) scripts in their respective repos still exist for setups that
  pull images independently. The compose-managed approach in this directory
  is the recommended path for local one-box use.