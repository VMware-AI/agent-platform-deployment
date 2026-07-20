# docs/

This directory holds **operations manuals** and **user guides** — content that
operators need on the target machine (not source-tree developer docs).

## Conventions

- One file per topic; filename uses kebab-case + a short noun phrase
  (`<scope>-<topic>.md`). Avoid generic names like `MANUAL.md`.
- Bilingual content uses the same basename with a locale suffix:
  `<file>.md` for English (default), `<file>.zh-CN.md` for Simplified Chinese.
  Both files are independent — no translation macros.
- Cross-references between docs use repo-relative paths so they work both in
  the source tree and in a packaged release tarball.

## Index

| File | Scope | Audience |
|---|---|---|
| [dc-standalone-operations.md](dc-standalone-operations.md) | Deploy / health-check / update / uninstall of the `dc-standalone` flavor | Operators running the agent-platform stack on a single host via docker-compose |
| [dc-standalone-operations.zh-CN.md](dc-standalone-operations.zh-CN.md) | 同上，简体中文版 | Same |

## Where things go (decision tree)

| If you're writing… | Put it in… |
|---|---|
| A how-to for an operator running the stack | `docs/<flavor>-operations.md` |
| A developer doc (architecture, code layout, build) | Top-level `README.md` or per-component `README.md` (e.g. `docker-compose/standalone/README.md`) |
| Release notes / version history | `CHANGELOG.md` at repo root |
| An ADR or design doc | `docs/` with a clear filename (e.g. `docs/secrets-key-rotation.md`) |

## Adding a new doc

1. Pick the right location per the decision tree above.
2. Use the existing English filename pattern as a template.
3. If you need a Chinese version, mirror it with the `.zh-CN.md` suffix.
4. Add a row to the **Index** table above.
5. If the doc ships inside a release tarball, update the relevant
   `Makefile` `package-<flavor>` recipe to copy the new file in.