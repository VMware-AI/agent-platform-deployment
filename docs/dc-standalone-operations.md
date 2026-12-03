# RUNBOOK — dc-standalone operator guide

This runbook covers the **operational** side of dc-standalone: how to deploy,
check health, update config, and tear down. The narrative quickstart is in
[README.md](README.md); this file is the detailed, step-by-step reference.

> Tarball layout (what `make package-dc-standalone` ships):
>
> ```
> agent-platform-dc-standalone-<v>/
> ├── install.sh, verify.sh, uninstall.sh
> ├── manifest.yaml, README.md, dc-standalone-operations.md  ← this file (English)
> │                       # or dc-standalone-operations.<locale>.md when localized
> ├── .env.example
> ├── prometheus.yml.tmpl                ← install.sh renders this → ./prometheus.yml
> ├── config/                              ← litellm-config.yaml (no prometheus.yml here)
> ├── manifests/
> │   ├── docker-compose.yml + init-db.sh
> │   ├── grafana/
> │   ├── otel-collector/
> │   │   ├── config.template.yaml        ← install.sh renders this → ./config.yaml
> │   │   ├── env.example                 ← copy to ./env to override OTEL_* knobs
> │   │   └── README.md
> │   └── shared-spans/.gitkeep           ← runtime jsonl lives here (gitignored)
> └── scripts/preflight.sh + load-images.sh
> ```
>
> Sibling: `agent-platform-marketplace-dist-<v>/dist/` (agent-package bundle),
> `agent-platform-images-<v>-<arch>/images/images.tar.gz` (offline image bundle
> — the release ships no image bundle; export your own)

---

## 1. Deploy from a release tarball

The release publishes the **flavor tarball** and the **marketplace
agent-package bundle**. It ships **no image bundle** — the default install
pulls every image from `quay.io` at install time, so the target host needs
registry access. [§1.1](#11-offline-install-no-registry-access-on-the-target)
covers the air-gapped case.

```bash
# On the target host (Linux box, docker installed):
mkdir -p /opt/agent-platform && cd /opt/agent-platform

# Lay out the tarballs as siblings:
tar -xzf /path/to/agent-platform-dc-standalone-<v>.tar.gz  # produces agent-platform-dc-standalone-<v>/
# optional — the agent-package bundle (441MB). Must be a SIBLING of the
# flavor dir: install.sh looks for ../agent-platform-marketplace-dist-*/dist
tar -xzf /path/to/agent-platform-marketplace-dist-<v>.tar.gz # produces agent-platform-marketplace-dist-<v>/

cd agent-platform-dc-standalone-<v>
cp .env.example .env

# (optional) edit .env — see §3 for the knobs you actually need to set
$EDITOR .env

./install.sh
```

### 1.1 Offline install (no registry access on the target)

Export the images first, on a host that can reach `quay.io`, then bring the
bundle to the target.

**Which images.** [`origin-images-list.txt`](../origin-images-list.txt) is the
canonical list — one `<repo>:<tag>` per line, and the same refs the compose /
helm manifests use by default:

| Image | Role |
|---|---|
| `quay.io/vmware-ai/litellm:v1.89.4` | LiteLLM data plane |
| `quay.io/vmware-ai/agent-platform-backend:latest` | backend control plane |
| `quay.io/vmware-ai/agent-platform-console:latest` | console SPA + nginx |
| `quay.io/vmware-ai/postgres:16` | postgres |
| `quay.io/vmware-ai/redis:7` | redis |
| `quay.io/vmware-ai/prometheus:v3.5.4` | prometheus |
| `quay.io/vmware-ai/grafana:10.4.0` | grafana |
| `quay.io/vmware-ai/opentelemetry-collector-contrib:0.110.0` | OTel collector (request-log ingest) |
| `quay.io/vmware-ai/agent-marketplace-api:latest` | marketplace-api (agent packages + skills) |

**How to export.** Build the bundle for the target's architecture (`amd64`
for x86_64, `arm64` for aarch64):

```bash
make package-images-amd64      # → dist/agent-platform-images-<ver>-amd64.tar.gz
make package-images-arm64      # → dist/agent-platform-images-<ver>-arm64.tar.gz
```

That pulls each image at the target arch, `docker save`s them into one
tarball, gzips it, writes `SHA256SUMS` next to it, and tars the whole
`agent-platform-images-<ver>-<arch>/` tree. To do it by hand:

```bash
case "$(uname -m)" in
  x86_64)  IMG_ARCH=linux/amd64 ;;
  aarch64|arm64) IMG_ARCH=linux/arm64 ;;
esac

while read -r img; do
  [[ -z "$img" || "$img" == \#* ]] && continue
  docker pull --platform="$IMG_ARCH" "$img"
done < origin-images-list.txt

docker save --platform="$IMG_ARCH" \
  -o images.tar $(grep -v '^#' origin-images-list.txt | grep -v '^$')
gzip images.tar
sha256sum images.tar.gz > SHA256SUMS
```

**Deploy offline on the target.** Bring the bundle over (scp, sneakernet,
USB…), extract it as a **sibling** of the flavor dir, then run the same
`install.sh`:

```bash
cd /opt/agent-platform
tar -xzf "agent-platform-images-<ver>-amd64.tar.gz"   # → ./agent-platform-images-<ver>-amd64/
tar -xzf agent-platform-dc-standalone-<ver>.tar.gz    # → ./agent-platform-dc-standalone-<ver>/
cd agent-platform-dc-standalone-<ver>
cp .env.example .env
$EDITOR .env
./install.sh    # finds ../agent-platform-images-*/images/images.tar.gz → docker load
```

`install.sh` looks for the bundle next to the flavor dir
(`../agent-platform-images-*/images/images.tar.gz`) and does `docker load`
instead of `docker compose pull`. If the bundle lives somewhere else, pass
`--images=<path-to-images.tar.gz>`.

`install.sh` will, in order:

1. Validate `--env-file` if passed, otherwise generate `.env` from
   `.env.example` via the embedded secret-fill step (mirrors
   `common/scripts/generate-secrets.sh`).
2. Validate `EXTERNAL_IP` — refuses empty / `0.0.0.0` / `localhost` /
   `127.x.x.x` / `::1`. Use a real LAN IP, not a placeholder.
3. Auto-generate any empty secrets: `LITELLM_MASTER_KEY`
   (`sk-local-<hex>`), `LITELLM_SALT_KEY`, `POSTGRES_PASSWORD`,
   `ADMIN_BOOTSTRAP_PASSWORD` (mixed-case base64, complexity-compliant),
   `SECRETS_ENCRYPTION_KEY` (32-byte hex). Operator-supplied values are
   preserved. `SECRETS_ENCRYPTION_KEY` is **also** mirrored to a sibling
   `.secrets_encryption_key` file for backup.
4. Default any missing-but-referenced values in `.env` (e.g. `POSTGRES_USER`,
   `POSTGRES_DB`) so the compose file never sees a blank string.
5. Bootstrap TLS — `${SSL_CERT_PATH:-certs/tls.crt}` / `${SSL_KEY_PATH:-certs/tls.key}`.
   Reuse operator-supplied files verbatim if present, else generate a
   365-day self-signed cert with SAN for `EXTERNAL_IP`, `127.0.0.1`,
   `localhost` (so `curl -k` from the host works for smoke tests).
6. Auto-fill `ALLOWED_ORIGINS` — set to `https://${EXTERNAL_IP}` if empty
   (console always serves HTTPS, default port 443, so no port suffix);
   append if non-empty but missing that URL.
7. Run `scripts/preflight.sh` (docker, compose plugin, arch, disk).
8. Verify SHA256 against `manifest.yaml` if a non-empty `images.sha256`
   is set, then `scripts/load-images.sh ../agent-platform-images-*/images/images.tar.gz`
   → `docker load -i`. Only happens when the operator built their own
   image bundle and left it as a sibling — otherwise the install pulls
   from the registry (`docker compose pull`), since this release ships no
   image bundle.
9. **Render `prometheus.yml.tmpl` → `prometheus.yml`** in `manifests/` —
   substitutes the same `LITELLM_MASTER_KEY` into Bearer credentials so
   prometheus can scrape litellm's `/metrics`. Re-renders every install so
   rotated keys are picked up automatically, and signals the running
   prometheus (`SIGHUP`) when the file actually changed — its own fsnotify
   watch does not always fire through a bind mount, and a stale bearer
   token leaves the litellm target DOWN with 401. The file is written in
   place (same inode) because the container bind-mounts that exact file.
   Rendered file is gitignored + mode 644 (world-readable so the prometheus
   container's `nobody` user can read it).
10. `docker compose -f manifests/docker-compose.yml --env-file .env
    -p agent-platform up -d`. Compose uses only `./...` bind-mount paths
    relative to its own dir; no per-flavor env vars to wire up.
11. `./verify.sh` — smoke test the **9 containers** + **8 HTTP probes** +
    prometheus target-state check (incl. grafana + litellm + self) +
    a database-authentication probe.

**Expected duration**: 60–120s on a warm docker cache (image pull + first-time
postgres init + backend migrations).

---

## 2. Deploy from the source tree (online)

```bash
git clone <repo>
cd agent_platform-deployment/docker-compose/standalone
./install.sh
```

`install.sh` auto-detects the layout — same flow as §1 but:

- It runs from the source tree; the compose file's `./...` bind-mounts
  resolve to `manifests/` next to the compose file itself (same as in the
  tarball — no layout switching).
- It does `docker compose pull` instead of `load-images.sh`, so the images
  come from the registry directly. Requires outbound network to
  `quay.io/vmware-ai/*` and `quay.io/agent-platform-*`.
- It invokes `./verify.sh` at the end, so the smoke-test summary matches §1.

---

## 3. Browser access from another machine

By default the stack binds services to two distinct interfaces:

| Service | Host bind | Container port | Notes |
|---|---|---|---|
| console | `${BIND_IP:-0.0.0.0}:${CONSOLE_HTTPS_PORT:-443}` → EXTERNAL_IP-aware | 443 (HTTPS) | The console image always serves HTTPS; this is the URL you open. |
| console | `${BIND_IP:-0.0.0.0}:${CONSOLE_HTTP_PORT:-80}` → EXTERNAL_IP-aware | 80 (HTTP) | Plain-HTTP entry that 301-redirects to the HTTPS one. |
| backend | `127.0.0.1:${BACKEND_PORT:-8080}` | 8080 | Loopback only — proxied through the console. |
| litellm | `127.0.0.1:4000` | 4000 | Loopback only — same as backend. |
| prometheus | `${BIND_IP:-0.0.0.0}:9090` | 9090 | Exposed for ad-hoc inspection of the scrape state. |
| grafana | `${BIND_IP:-0.0.0.0}:3000` | 3000 | Exposed for dashboards. |

Decide the listen interface with these knobs:

1. **`EXTERNAL_IP`** — required, the IP you put in the browser URL.
   `.env.example` ships it empty and `install.sh` rejects empty /
   `0.0.0.0` / `localhost` / `127.x.x.x` / `::1`:
   ```bash
   EXTERNAL_IP=192.168.1.42   # only this NIC serves the UI
   ```
2. **`CONSOLE_HTTPS_PORT`** — host port mapped to console :443 (HTTPS).
   Default 443. To avoid root on Linux (binding <1024 needs
   `CAP_NET_BIND_SERVICE`), set:
   ```bash
   CONSOLE_HTTPS_PORT=8443
   ```
   Then visit `https://<EXTERNAL_IP>:8443/` (not `:443`). The console's
   plain-HTTP entry follows it — the redirect target is the *public* HTTPS
   port, so `http://<EXTERNAL_IP>/` lands on `:8443` too.
   `CONSOLE_HTTP_PORT` (default 80) moves the plain-HTTP entry independently;
   leave it alone unless 80 is taken.
   > Older `.env` files carry a bare `CONSOLE_PORT=80`. It used to name the
   > plain-HTTP port and was never honoured (the compose hardcoded both
   > ports), so `install.sh` migrates it to `CONSOLE_HTTP_PORT` and says so.
3. **`BIND_IP`** — overrides the listen-side interface independently
   of `EXTERNAL_IP`. Defaults to `0.0.0.0`. Set this if you want the
   console/grafana/prometheus to bind only on a specific NIC even when
   `EXTERNAL_IP` is on a different one (e.g. dual-homed servers).
4. **`ALLOWED_ORIGINS`** is auto-managed by `install.sh` — set to
   `https://${EXTERNAL_IP}` if empty (or `https://${EXTERNAL_IP}:<port>` when
   the console isn't on 443 — a browser's `Origin` header carries the port
   only when it isn't the scheme default); appended if non-empty but missing
   that URL. You usually don't need to touch it.

**First login** — after a successful install, the `install.sh` banner prints
the console URL and bootstrap credentials:

- URL: `https://${EXTERNAL_IP}[:${CONSOLE_HTTPS_PORT:-443}]/`
- Username: `admin@platform.local`
- Password: `${ADMIN_BOOTSTRAP_PASSWORD}` — auto-generated on first run if
  you didn't set one in `.env`. Read the current value with
  `grep ^ADMIN_BOOTSTRAP_PASSWORD .env`.
- Self-signed cert → browser will warn on first visit; click *Advanced →
  Proceed*, or replace `SSL_CERT_PATH` / `SSL_KEY_PATH` with your own cert
  (e.g. Let's Encrypt) and re-run `./install.sh up` to silence it permanently.

**Re-apply** the changes:

```bash
./install.sh up                                # both modes — re-runs up -d
# OR (source tree, same effect):
docker compose -p agent-platform up -d
```

The `ALLOWED_ORIGINS` change alone only needs a backend restart:

```bash
docker compose -p agent-platform restart backend
```

---

## 4. Health checks

`verify.sh` exercises the 9 named containers plus 8 HTTP probes plus a
prometheus scrape-state assertion plus a database-authentication probe. Every
check should pass silently (exit 0, no output). The recipes below are the
same probes `verify.sh` runs.

```bash
# Container-level (no network)
docker compose -p agent-platform ps   # 9 should be "running" / "healthy":
                                       # litellm, postgres, redis,
                                       # litellm-prometheus,
                                       # agent-platform-backend,
                                       # agent-platform-console, grafana,
                                       # otel-collector, marketplace-api

# HTTP probes
curl -fsS http://localhost:4000/health/liveliness                    # litellm
# Prom + console + grafana + marketplace bind EXTERNAL_IP-side. Use that IP,
# not loopback:
PROM_HOST="${EXTERNAL_IP:-127.0.0.1}"
curl -fsS "http://${PROM_HOST}:9090/-/ready"                          # prometheus
# Prom must actually be scraping litellm (Bearer auth in rendered
# prometheus.yml). Should report ≥2 active up-targets (litellm + self).
curl -fsS "http://${PROM_HOST}:9090/api/v1/targets?state=active" \
  | grep '"health":"up"'
curl -fsS "http://localhost:${BACKEND_PORT:-8080}/healthz"             # backend
# readiness — actually queries the database and redis (/healthz is liveness
# only: it answers 200 even when the backend cannot reach its dependencies)
curl -fsS "http://localhost:${BACKEND_PORT:-8080}/healthz/ready"
# postgres authentication — connect over the container's own address, NOT
# 127.0.0.1: pg_hba exempts loopback with `trust`, so only the network path
# actually checks the password. The password is expanded inside the container
# so it stays out of the host's process list.
PG_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' postgres \
  | awk '{print $1}')"
docker exec postgres sh -c \
  'PGPASSWORD="$POSTGRES_PASSWORD" psql -h "$1" -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "select 1"' \
  sh "${PG_IP}"
# console SPA — HTTPS with the self-signed cert → -k. The port is the HOST
# port (CONSOLE_HTTPS_PORT), the container always listens on 443.
curl -fsSk "https://${PROM_HOST}:${CONSOLE_HTTPS_PORT:-443}/"
# In-network reach for the console (catches Mac/OrbStack quirks where the
# host-side EXTERNAL_IP bind may be unreachable even when the container is up).
# Container-internal port 443; curl -k -L because the cert is self-signed.
docker exec grafana curl -ksS -L -o /dev/null -w '%{http_code}' \
  "https://console:443/"
curl -fsS "http://${PROM_HOST}:3000/api/health"                       # grafana
# marketplace-api — /api/v1/health is the only anonymous endpoint. Self-signed
# cert (it reuses the console's) → -k.
curl -fsSk "https://${PROM_HOST}:${MARKETPLACE_PORT:-8443}/api/v1/health"

# End-to-end GraphQL (browser → console → backend) — only after the console is up
curl -fsS -X POST "http://localhost:${BACKEND_PORT:-8080}/query" \
  -H 'Content-Type: application/json' \
  -d '{"query":"{ __typename }"}'
# should return JSON with "data": {"__typename": "Query"}

# One-shot smoke test (mirrors what install.sh runs)
./verify.sh
```

### 4.1. Marketplace health

Two independent things can break here, and they look different:

```bash
# 1) Is the service itself up?
curl -fsSk "https://${EXTERNAL_IP}:${MARKETPLACE_PORT:-8443}/api/v1/health"
# 401 → the service is up but you hit an authenticated endpoint (health is
#       anonymous, so a 401 here means you used the wrong path).

# 2) Is the BACKEND talking to it? The backend logs one line at startup:
docker compose -p agent-platform logs backend | grep -i marketplace
```
- `marketplace sync: enabled endpoint=... interval=5m0s dataDir=...` → wired up.
- `marketplace sync: disabled (MARKETPLACE_API_BASE_URL unset)` → the backend
  has no upstream; the marketplace features are off. Check `MARKETPLACE_API_BASE_URL`
  in `.env`.
- `marketplace sync: disabled — invalid config: ...` → the URL is malformed.

The container also carries a compose healthcheck (the marketplace-api image has
no curl/wget, so the probe goes through `openssl s_client`):

```bash
docker compose -p agent-platform ps marketplace-api   # STATUS = healthy
```

**`MARKETPLACE_API_USERNAME` must not be empty.** The backend's marketplace
client only attaches the Basic-Auth header when the username is non-empty —
an empty value means *no* Authorization header at all, and marketplace-api
answers 401 to every catalog / skills / schema request. The compose file
defaults it to `marketplace`; if you overrode it to an empty string, the
marketplace features silently do nothing:

```bash
docker compose -p agent-platform exec backend env | grep MARKETPLACE_API_USERNAME
```

**Skill packages are capped at 50 MiB.** Three limits, outermost first: the
console's nginx `client_max_body_size 64m` → the backend's 60 MiB request
cap → marketplace-api's 50 MiB file cap. A bigger package comes back as
marketplace-api's `bad_skill_zip` / `invalid_multipart` (400) — **not** an
nginx 413 — which means the request made it through the whole chain and the
package itself was too big.

**Can't reach the database after changing `POSTGRES_PASSWORD`?** Postgres
reads `POSTGRES_PASSWORD` only when the data directory is first initialised;
changing the value in `.env` afterwards has no effect — the volume still
holds the old password, and the symptom is `P1000: Authentication failed`
(or litellm failing to start, since it is `depends_on: litellm:
service_healthy`).

**You no longer have to recreate the volume.** `install.sh` treats `.env` as
the single source of truth and aligns the *live* database to it on every
install (password, role name and database name alike) — no data is lost:

```bash
# edit POSTGRES_PASSWORD in .env, then
./install.sh up
# >>> postgres: password for role 'agentplatform_user' aligned with .env
```

How that is possible without knowing the current password: the image's
`pg_hba.conf` keeps `local all all trust` and `host all all 127.0.0.1/32
trust`, so a connection from *inside* the container over the loopback
interface is accepted without credentials — an `ALTER ROLE` is enough.
install.sh connects over TCP (`-h 127.0.0.1`) rather than the unix socket
on purpose: that is what distinguishes the entrypoint's init-phase
temporary server (socket only) from the real one.

Renaming the role (`POSTGRES_USER`) works too — the old role stays, and
install.sh creates the new one (`SUPERUSER`).

**verify.sh keeps an eye on this drift.** It connects with the `.env`
password over the **network** path (the scram rule — not the loopback
`trust` exemption) and reports:

```
✓ postgres accepts the .env password over the network path
✗ postgres REJECTS the .env password (POSTGRES_PASSWORD does not match the volume)
```

The second line means the database and `.env` disagree: run `./install.sh up`
to realign (or do it by hand — note that `down -v` is *not* the way to
change a password):

```bash
docker compose -p agent-platform exec -T postgres \
  psql -h 127.0.0.1 -U agentplatform_user -d postgres \
  -c "ALTER USER agentplatform_user WITH PASSWORD 'the-new-password'"
```

**`down -v` deletes the whole data volume** (every row of real data). It is
not a password-change procedure — only reach for it when you really want to
start from an empty database.

Then confirm the catalog actually landed in the DB (only non-empty when the
`agent-platform-marketplace-dist-<v>` bundle was extracted — see below):

```bash
docker compose -p agent-platform exec postgres \
  psql -U agentplatform_user -d agentplatform -c \
  'select name, runtime_type, count(*) from agent_marketplace_templates group by 1,2;'
```

If this is empty and the sync line says "enabled", the upstream catalog is
empty — the seed was used instead of the real bundle. See
[the marketplace section in the flavor README](../docker-compose/standalone/README.md#22-marketplace-agent-packages--skills).

If the `marketplace-api` container is restarting in a loop, the usual cause is
a missing or incomplete `dist/`: the process exits(1) when `dist/index.json`
can't be read, or when a tarball the index references is missing / its sha256
sidecar doesn't match. Check `docker compose logs marketplace-api` for the
`load index.json` / `validate dist/` error.

---

## 5. Updating config

| Knob | What it controls | Reload scope |
|---|---|---|
| `EXTERNAL_IP`, `BIND_IP` | Bind interface for console/grafana/prometheus | `docker compose up -d` (recreates containers with new port mappings) |
| `CONSOLE_HTTPS_PORT`, `CONSOLE_HTTP_PORT` | Host ports mapped to console :443 (HTTPS) / :80 (HTTP redirect) | `docker compose up -d` |
| `BACKEND_PORT` | Host port mapped to backend :8080 (loopback) | `docker compose up -d` |
| `ALLOWED_ORIGINS` | Backend CORS allowlist | `docker compose restart backend` |
| `ADMIN_BOOTSTRAP_PASSWORD` | Admin login | `docker compose restart backend` |
| `LITELLM_RECONCILE_*`, `POOL_SYNC_*`, `DB_MAX_*`, `SECRETS_AUDIT_ENABLED`, `SECRETS_ROTATION_INTERVAL_SECONDS` | Backend runtime tuning | `docker compose restart backend` |
| `LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY` | litellm admin API | **re-run `./install.sh up`** — it re-renders `prometheus.yml` with the new key and signals prometheus to reload (a plain `docker compose restart litellm` leaves prometheus scraping with the old bearer → the litellm target goes DOWN with 401) |
| `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` | DB identity | **Not live-updatable** — re-run `./install.sh up`, which aligns the live database to `.env` (no data loss) |
| `IMAGE_REGISTRY` | Mirror all images to a private registry | `docker compose pull && docker compose up -d` |
| `LITELLM_IMAGE` / `BACKEND_IMAGE` / `CONSOLE_IMAGE` / `POSTGRES_IMAGE` / `REDIS_IMAGE` / `PROMETHEUS_IMAGE` / `GRAFANA_IMAGE` | Per-service image tag | `docker compose pull && docker compose up -d` |

After any change, re-run `./verify.sh`.

---

## 6. Logs & debugging

```bash
# Tail one service
docker compose -p agent-platform logs -f --tail=100 backend
docker compose -p agent-platform logs -f --tail=100 litellm
docker compose -p agent-platform logs -f --tail=100 console

# Tail everything
docker compose -p agent-platform logs -f --tail=50

# Shell into a container
docker compose -p agent-platform exec backend sh
docker compose -p agent-platform exec postgres psql -U agentplatform_user agentplatform

# Inspect compose state
docker compose -p agent-platform ps -a
docker compose -p agent-platform top backend
```

Common failures and where to look first:

| Symptom | First check |
|---|---|
| Console 502 on `/query` | `docker compose logs backend` (most likely migration or DB connection) |
| CORS error in browser console | `ALLOWED_ORIGINS` in `.env` doesn't include `https://${EXTERNAL_IP}` (install.sh manages this) |
| Backend won't start | `docker compose logs backend` (likely `DATABASE_URL` or `SECRETS_ENCRYPTION_KEY` issue) |
| Console shows HTTPS cert warning | Self-signed — expected. Pre-place your cert at `SSL_CERT_PATH` / `SSL_KEY_PATH` to silence. |
| litellm returns 500 on `/key/generate` | `docker compose logs litellm` (DB schema not migrated — first boot takes ~10s) |
| Prometheus 502 on scrape | `docker compose logs litellm-prometheus` (config syntax error in `prometheus.yml` — re-installed every run from `prometheus.yml.tmpl`) |
| Console `/observability/requests` shows no data | `docker compose logs otel-collector` (collector down — also `requestlog_spans` symlink?) + `ls -lh manifests/shared-spans/` (jsonl growing?) + `docker compose logs backend | grep requestlog` |

### 6.1. Request-log ingest (LiteLLM → OTel → backend → request_logs)

The "Request Log" page in the console reads from the `request_logs`
table. The backend populates it via a file-ingest worker that tails
`requestlog-spans.jsonl`, written by the `otel-collector` container to
its own `/shared` directory (host path:
`manifests/shared-spans/requestlog-spans.jsonl`).

The OTel collector receives spans from LiteLLM's `otel_v2` callback.
For that callback to fire, **both** `litellm_settings.callbacks: [otel]`
in [manifests/litellm-config.yaml](../docker-compose/standalone/manifests/litellm-config.yaml)
**and** `OTEL_EXPORTER_OTLP_ENDPOINT` in
[manifests/docker-compose.yml](../docker-compose/standalone/manifests/docker-compose.yml)
must point at the collector — they're independent code paths in
LiteLLM v1.89.4; if either is missing, roughly half the spans vanish.

#### Architecture & paths

| Layer | Path / endpoint |
|---|---|
| Backend env | `REQUESTLOG_SHARED_DIR=/shared` (hardcoded in compose; the host path is `./shared-spans` mounted to `/shared` in both the otel-collector and the backend containers) |
| otel-collector → host | `./shared-spans:/shared` (docker-compose bind-mount on **both** the `otel-collector` and `backend` services — same host dir, same in-container path) |
| otel-collector receivers | OTLP/gRPC `127.0.0.1:4317`, OTLP/HTTP `127.0.0.1:4318` |
| Backend worker | `internal/requestlog/file_ingest.go` (scan every `REQUESTLOG_INGEST_INTERVAL_SECONDS`, batch `REQUESTLOG_INGEST_BATCH_SIZE`) |
| Retention | daily cleanup, hardcoded `30 * 24h`; cadence `REQUESTLOG_RETENTION_INTERVAL_HOURS` |
| Dead-letter | malformed spans → `requestlog_deadletters` table; inspect via `SELECT * FROM requestlog_deadletters ORDER BY created_at DESC LIMIT 10` |

#### Quick verification

1. Confirm the otel-collector container is up:
   `docker compose -p agent-platform ps otel-collector` (in the
   flavor root).
2. Confirm the shared jsonl is being written:
   `ls -lh manifests/shared-spans/` — should show
   `requestlog-spans.jsonl` (growing) and possibly
   `requestlog-spans.jsonl.processed` (worker has ingested it).
3. Confirm the backend is reading it — the backend log should show
   `[requestlog] shared-dir OK (…)` at startup and periodic
   `[requestlog] ingestFile scan done: N lines, N usable, N errors`.
4. Fire a chat-completion through LiteLLM (the demo page or curl):
   ```bash
   curl -X POST http://localhost:4000/v1/chat/completions \
     -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
     -H 'Content-Type: application/json' \
     -d '{"model":"gpt-3.5-turbo","messages":[{"role":"user","content":"hi"}]}'
   ```
5. Within ~10s, the row appears in `request_logs` and the console
   `/observability/requests` page reflects it.

#### Tuning

| Knob | Env var (in `manifests/otel-collector/env`) | Default | Effect |
|---|---|---|---|
| OTel flush frequency | `OTEL_BATCH_TIMEOUT` | `1s` | Lower = less latency, more I/O |
| OTel flush size | `OTEL_BATCH_SIZE` | `1000` | Higher = fewer file flushes |
| jsonl rotation size | `OTEL_FILE_MAX_MB` | `100` | Roll jsonl when this large |
| jsonl rotation age | `OTEL_FILE_MAX_DAYS` | `1` | Roll jsonl after this many days |
| jsonl backups kept | `OTEL_FILE_MAX_BACKUPS` | `3` | Older rolled files are deleted |
| Worker scan interval | `REQUESTLOG_INGEST_INTERVAL_SECONDS` | `5` | Lower = less latency, more CPU |
| Worker batch size | `REQUESTLOG_INGEST_BATCH_SIZE` | `100` | Higher = fewer DB transactions |
| Backend ingest startup | `REQUESTLOG_INGEST_MODE` | `warn` | `warn`/`fail`/`off` — `fail` refuses backend boot when shared dir is unreachable |
| Retention window | *(hardcoded)* | `30 days` | Change in `internal/requestlog/retention.go:21` |
| Retention scan cadence | `REQUESTLOG_RETENTION_INTERVAL_HOURS` | `24` | |

To change OTel knobs, edit `manifests/otel-collector/env` and re-run
`./install.sh up` — the script regenerates `manifests/otel-collector/config.yaml`
from the template. See
[manifests/otel-collector/README.md](../docker-compose/standalone/manifests/otel-collector/README.md)
for the full local config story.

#### Troubleshooting

- **No rows in `request_logs`?**
  1. `docker compose -p agent-platform logs otel-collector | grep -i error` — should be empty.
  2. `docker compose -p agent-platform exec otel-collector ls /shared/` — should show `.jsonl` files.
  3. `docker compose -p agent-platform logs backend | grep requestlog` — should show successful scan ticks.
  4. `SELECT * FROM requestlog_deadletters ORDER BY created_at DESC LIMIT 10`
     in the backend's Postgres — any malformed spans.
- **Backend startup warns about shared-dir?**
  - Confirm the same path is visible to both processes: both the
    `otel-collector` and `backend` services bind-mount
    `./shared-spans:/shared`, so they share the same in-container
    path automatically.
  - Quick test: `ls "$REQUESTLOG_SHARED_DIR"` (host) and
    `docker compose -p agent-platform exec otel-collector ls /shared/` should
    show the same files.
  - Set `REQUESTLOG_INGEST_MODE=fail` to make the backend refuse to
    start on misconfiguration, surfacing the issue immediately instead
    of at the next span.
- **OTel collector exits after start?**
  The image is distroless (no shell, no healthcheck). Check
  `docker compose -p agent-platform logs otel-collector` — the most
  common cause is a malformed `config.yaml` after editing `env`; re-run
  `./install.sh up` to regenerate.

---

## 7. Stop vs uninstall

| Command | Containers | Volumes (pg_data, redis_data, litellm_prom_data, grafana_data) | Compose-declared images | `.env`, `.secrets_encryption_key`, `certs/`, `manifests/prometheus.yml` | Sibling `agent-platform-images-*/` bundle |
|---|---|---|---|---|---|
| `./install.sh down` | removed | kept | kept | kept | kept |
| `./install.sh status` | (no teardown; shows state) | — | — | — | — |
| `./uninstall.sh` | removed | **wiped** (compose `down -v`) | kept | kept | kept |
| `./uninstall.sh --purge` | removed | wiped | **removed** (`--rmi all`) | **deleted** | **kept** |
| `./uninstall.sh --purge -y` | same as `--purge`, no confirmation prompt | | | | |

Notes:

- The volumes live in docker's named-volume store, not in your install root.
  `./uninstall.sh` removes them because it adds `--volumes` to
  `docker compose down`. If you moved `pg_data` to a host bind-mount,
  you'll need to `rm -rf` it manually — `--purge` won't touch host bind-mounts.
- **`--purge` deletes `.secrets_encryption_key`**. This is intentional and
  destructive: losing it strands every encrypted credential in
  `platform_secrets`. **Back it up before `--purge` if you might want to
  recover any encrypted credentials.**
- The `agent-platform-images-*/` and `agent-platform-marketplace-dist-*/`
  dirs are siblings (not under install root) that the operator extracted
  from the offline image-bundle / agent-package tarballs.
  **`--purge` does NOT remove them** — they're the operator's install
  artifacts, not runtime state. Keeping them lets the next `./install.sh up`
  reuse the bundles without re-downloading / re-extracting. To remove them
  manually: `rm -rf <flavor-root>/../agent-platform-images-*`,
  `rm -rf <flavor-root>/../agent-platform-marketplace-dist-*`.
- The TLS cert files inside `certs/` AND the staged copies under
  `manifests/tls.crt` / `manifests/tls.key` (install.sh stages them there
  so compose's relative-path bind-mounts work) are both removed by `--purge`.

---

## 8. Reinstall / upgrade

To move to a newer version while keeping data:

1. `./install.sh down` (stops containers, **keeps volumes and configs**).
2. Replace the install-root directory with the new tarball.
3. **Restore `.env` and `.secrets_encryption_key`** from backup, OR let
   `install.sh` generate new ones (this will strand all encrypted
   credentials because the new `SECRETS_ENCRYPTION_KEY` won't match
   the old DB rows).
4. `cd <new-install-root> && ./install.sh`.

Image upgrade only (no compose changes):

```bash
docker compose -p agent-platform pull
docker compose -p agent-platform up -d
```

---

## 9. Filesystem layout after install

```
<deploy-root>/                              # the dir the tarballs were extracted into
├── agent-platform-images-<v>-<arch>/     # offline image bundle (sibling; optional — NOT in the release, build your own)
├── agent-platform-marketplace-dist-<v>/   # agent-package bundle (sibling; optional)
│   └── dist/                              #   index.json + *.tar.gz + *.sha256
└── agent-platform-dc-standalone-<v>/      # ← the install-root
    ├── .env                              # created by install.sh (or by `cp .env.example .env`)
    ├── .secrets_encryption_key           # created by install.sh (mirror of SECRETS_ENCRYPTION_KEY)
    ├── certs/tls.crt + tls.key           # created by install.sh if SSL_CERT_PATH/SSL_KEY_PATH unset
    ├── install.sh, verify.sh, uninstall.sh
    ├── README.md, dc-standalone-operations.md
    ├── manifest.yaml
    ├── prometheus.yml.tmpl               # source for the rendered config
    ├── prometheus.yml                    # generated; gitignored; mode 644
    ├── config/
    │   └── litellm-config.yaml
    ├── manifests/
    │   ├── docker-compose.yml
    │   ├── init-db.sh
    │   ├── grafana/
    │   ├── otel-collector/
    │   │   ├── config.template.yaml      # template; rendered → ./config.yaml on install
    │   │   ├── env.example               # source for ./env (overrides)
    │   │   ├── env                       # generated on first run; gitignored
    │   │   ├── config.yaml               # rendered; gitignored; mode 644
    │   │   └── README.md
    │   ├── marketplace/                  # marketplace-api (agent packages + skills)
    │   │   ├── config.yaml               # marketplace-api config (bind-mounted ro)
    │   │   ├── seed/                     # empty-catalog fallback
    │   │   │   └── index.json            #   agents: [] — the service boots with it
    │   │   ├── dist/                     # agent package source (ro in the container)
    │   │   │   ├── index.json            #   populated by install.sh from the dist bundle or the seed
    │   │   │   └── *.tar.gz + *.sha256   #   agent packages (only with the dist bundle)
    │   │   ├── skills/                   # skill zip storage (rw in the container)
    │   │   │   └── .gitkeep              #   console「技能管理」uploads land here
    │   │   └── backend-data/             # backend's logo cache (bind-mounted)
    │   │       └── logos/                #   per-template logos, served at /static/marketplace-logos/
    │   └── shared-spans/                 # runtime jsonl (otel-collector writes, backend reads)
    │       └── .gitkeep                  # dir lives in git; jsonl contents gitignored
    └── scripts/…

# Docker state (NOT in <install-root>):
docker volume ls | grep agent-platform
  agent-platform_pg_data
  agent-platform_redis_data
  agent-platform_litellm_prom_data
  agent-platform_grafana_data
```
