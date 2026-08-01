# Local agent-platform stack — UI + backend + litellm + DB (one-box)

The `dc-standalone` flavor brings up **the whole stack on one host**:

| Component | Image | Host port | In-network |
|---|---|---|---|
| **agent-platform-console** (UI) | `quay.io/vmware-ai/agent-platform-console:latest` | `${CONSOLE_PORT:-443}` (HTTPS) + `:80` (HTTP→HTTPS redirect) | `console:443` |
| **agent-platform-backend** (control plane) | `quay.io/vmware-ai/agent-platform-backend:latest` | `${BACKEND_PORT:-8080}` | `backend:8080` |
| LiteLLM (data plane) | `quay.io/vmware-ai/litellm:v1.89.4` | `4000` | `litellm:4000` |
| Postgres (shared) | `quay.io/vmware-ai/postgres:16` | `5433` | `postgres:5432` |
| Redis | `quay.io/vmware-ai/redis:7` | `6379` | `redis:6379` |
| Prometheus (litellm scrape, Bearer auth) | `quay.io/vmware-ai/prometheus:v3.5.4` | `9090` | `litellm-prometheus:9090` |
| **Grafana** (auto-provisioned LiteLLM dashboard) | `quay.io/vmware-ai/grafana:10.4.0` | `3000` | `grafana:3000` |
| **OTel collector** (requestlog ingest — drops spans onto shared jsonl the backend tails) | `quay.io/vmware-ai/opentelemetry-collector-contrib:0.110.0` | `4317` (gRPC) + `4318` (HTTP) — loopback only | `otel-collector:4317/4318` |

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
| **Release tarball** | `tar -xzf agent-platform-dc-standalone-<v>.tar.gz && cd … && ./install.sh` | `load-images.sh ../images/images.tar.gz` (offline bundle) |

First run:
- `install.sh` generates `.env` from `.env.example`. **`EXTERNAL_IP` is
  required** — install.sh refuses to start with an empty value, `0.0.0.0`,
  `localhost`, or any `127.x.x.x`/`::1` (loopback). Set it to a real server
  IP before running. (in this same dir)
  with random `LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY`, `POSTGRES_PASSWORD`,
  `ADMIN_BOOTSTRAP_PASSWORD`.
- `install.sh` generates `SECRETS_ENCRYPTION_KEY` (32-byte hex) into
  `.secrets_encryption_key` *and* `.env`. **Back this up** — losing the key
  strands every encrypted credential in `platform_secrets`.
  The backend's `DATABASE_URL` / `REDIS_URL` are derived automatically — they
  use the in-network service names (`postgres:5432`, `redis:6379`), not
  `127.0.0.1` (which inside a container resolves to the container itself and
  would miss the host's services).

After it boots:
- **Console (UI, externally accessible)**: `https://<EXTERNAL_IP>:${CONSOLE_PORT:-443}/`
  — open in any browser that can reach the host
- Backend GraphQL: `http://localhost:${BACKEND_PORT:-8080}/query` (loopback only)
- Backend Playground: `http://localhost:${BACKEND_PORT:-8080}/` (loopback only)
- LiteLLM gateway: `http://localhost:4000` (loopback only)
- Prometheus: `http://<EXTERNAL_IP>:9090/` (externally accessible)
- admin user: `admin` (password = `$ADMIN_BOOTSTRAP_PASSWORD`, or the binary's
  dev default + a forced first-login change, if blank)

> ⚠️ **First-time browser access** — if the browser is on a *different*
> machine than the server, you **must** add the URL you're using to
> `ALLOWED_ORIGINS` in `.env` before opening the console, or the backend
> will reject every `/query` request with a CORS error. The `install.sh`
> banner prints the exact line to add — copy it from there.
> See [dc-standalone-operations.md §3](../../docs/dc-standalone-operations.md) for the full procedure.

For health checks, log tails, config-update reload scope, uninstall, and
upgrade paths, see **[dc-standalone-operations.md](../../docs/dc-standalone-operations.md)**.

## Network topology

By default, only the **console** and **prometheus** are exposed to the
host's external network — console is the entry point for browsers,
prometheus is the entry point for monitoring/dashboards. Every other
service is bound to `127.0.0.1` (loopback only):

| Service | Bind | Reachable from |
|---|---|---|
| console (nginx + SPA + TLS, HTTPS on 443, HTTP→HTTPS redirect on 80) | `${EXTERNAL_IP:-0.0.0.0}:443` + `:80` | host external network + in-network `console` |
| litellm-prometheus | `${EXTERNAL_IP:-0.0.0.0}:9090` | host external network + in-network `litellm-prometheus` |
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
curl -sk https://localhost:${CONSOLE_PORT:-443}/                         # → console SPA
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

**Firewall**: make sure host ports **443** and **80** are open for browser /
monitoring access. Port 443 is the only HTTPS entry; 80 only serves the redirect.

**Ports 443 / 80 hardcoded**: unlike `BACKEND_PORT` and `CONSOLE_PORT`, these
are not env vars — they are part of the public HTTPS contract. If 443 is taken
on your host, edit the two `ports:` lines under the `console:` service in
`docker-compose.yml`.

## Notes

- `minimax` is OpenAI-compatible → `openai/<model>` prefix. Confirm your exact
  model id + base URL from your minimax console.
- ⚠️ For shared/prod use, pin the litellm image **digest** and exclude the
  poisoned 1.82.7 / 1.82.8 releases (see `research/litellm-proxy-deployment-and-api.md`).
- Single local instance needs no redis (redis only syncs rate-limit state
  across replicas) — kept on for parity with multi-node flavors.
- **Console port**: the console image exposes nginx on `:443` (HTTPS) and
  `:80` (HTTP→HTTPS redirect). We map `${CONSOLE_PORT:-443}` to `:443` on
  the host. On Linux/macOS, ports below 1024 require root or
  `CAP_NET_BIND_SERVICE`; if you can't bind 443, set `CONSOLE_PORT=8443`
  in `.env` and visit `https://localhost:8443/` instead.
- **Backend env vars** (`LITELLM_RECONCILE_*`, `POOL_SYNC_*`, `DB_MAX_*`,
  `SECRETS_*`, etc.) are forwarded verbatim from `.env` if set; otherwise the
  binary's own defaults apply. See `.env.example` for the full list, and
  `agent-platform-backend/deploy/start_backend_docker.sh` for the canonical
  description of each variable.
- The `start_backend_docker.sh` (backend) and `start_console_docker.sh`
  (console) scripts in their respective repos still exist for setups that
  pull images independently. The compose-managed approach in this directory
  is the recommended path for local one-box use.