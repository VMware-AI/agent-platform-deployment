# OTel Collector (requestlog ingest)

Wires LiteLLM OTel spans → local jsonl → backend ingest worker.

Layout:

- `config.template.yaml` — committed template; reads `${VAR}` placeholders.
- `config.yaml`         — rendered copy (envsubst applied by `start_litellm_and_db.sh`).
  Gitignored: every host resolves `${OTEL_*}` to its own values, so the rendered
  file is host-local state, not config.
- `env.example`         — all `${VAR}` knobs with their defaults; copy to `env`
  and edit to override.
- `env`                 — your overrides (gitignored).

Endpoints the collector exposes on the host:

- 4317/4318 — OTLP receivers (gRPC / HTTP). LiteLLM's `OTEL_EXPORTER_OTLP_ENDPOINT`
  in `docker-compose.yml` points here.

Spans are dropped on the sibling `../shared-spans/requestlog-spans.jsonl`,
which the backend's requestlog file_ingest worker reads. That directory is
runtime state — not config — and stays at `deploy/shared-spans/` (gitignored).
