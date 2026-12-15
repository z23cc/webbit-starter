# Webbit Persistent Starter (`z23cc/webbit-starter`)

[![CI](https://github.com/z23cc/webbit-starter/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/z23cc/webbit-starter/actions/workflows/ci.yml)

Production-shaped, cloneable starter consuming public Mooncakes **`z23cc/webbit@0.5.0`** and **`z23cc/webbit_native@0.5.0`** with an atomic single-database SQLite `IdempotencyStore`, pre-replay per-record ACL revocation, `write_outcome` on the wire, `reconcile_ops`, `RuntimeObserver`, and signal-aware `serve_graceful` shutdown.

## What's Inside

- `flagdesk_api_spec/` — pure multi-target (`native` / `js` / `wasm-gc`) DTOs, schemas, faults (`suggested_ops`, `Fault::validation`), and `OpSpec`s declaring `reconcile_ops`.
- `sqlite_store/` — NUL-safe `libsqlite3` C FFI (`sqlite3_bind_blob` / `sqlite3_bind_text` with exact byte length), atomic `BEGIN IMMEDIATE` business + receipt transaction, `abandon(lease) nocancel` rollback, and untouched `PRAGMA user_version`.
- `server/` — policies, pre-replay `authorize(C, I)` A/B revocation, `@tk.check_idempotency_store_conformance`, `TestHarness::new(idempotency=store)` three-transport replay parity over real SQLite, and live `NativeHttpServer` `RuntimeObserver` tests.
- `cmd/main/` — dual-mode `--http` / `--stdio` native server CLI with bounded O(1) `RuntimeStatsObserver` and `NativeHttpServer::serve_graceful` (`--report-stats` flushes JSON stats to `stderr` on `SIGINT`/`SIGTERM`).
- `verify_starter.py` — real `mcp` Python SDK end-to-end crash-recovery & signal-shutdown harness (`HTTP write -> SIGKILL -> MCP STDIO replay -> HTTP & Streamable HTTP replay -> SIGTERM graceful stats -> Guard Malloc`).
- `SKILL.md` — drop-in Coding Agent skill for authoring Webbit `0.5.0` services.

## Quick Verification (Fresh Environment)

Prerequisites: MoonBit (`moonc v1.0.0-rc2+ca74ebe6d`), system SQLite3 dev headers (`libsqlite3-dev` on Linux / built-in on macOS), and `uv` (or Python 3 with `mcp` + `httpx`).

```sh
moon update
moon check --deny-warn --target native
moon check --deny-warn --target js flagdesk_api_spec
moon check --deny-warn --target wasm-gc flagdesk_api_spec
moon test --verbose --deny-warn --target native server
moon build --deny-warn --target native cmd/main
uv run --with mcp --with httpx python3 verify_starter.py \
  _build/native/debug/build/cmd/main/main.exe
```

## Run Locally

```sh
# HTTP + Streamable HTTP MCP (/mcp, /openapi.json, /llms.txt)
# Press Ctrl-C (SIGINT) or send SIGTERM to drain gracefully and print runtime stats:
./_build/native/debug/build/cmd/main/main.exe \
  --http --db ./flags.sqlite --addr 127.0.0.1:8080 --report-stats

# Local STDIO MCP sharing the exact same SQLite database & receipts
./_build/native/debug/build/cmd/main/main.exe \
  --stdio --db ./flags.sqlite --subject editor --tenant acme \
  --scopes flags:read,flags:write --report-stats
```

## Half-Day Pilot Onboarding Checklist

Use this checklist when adapting this template to your own service:

1. Rename `flagdesk_api_spec/` and replace the DTOs/schemas/specs while keeping `replay=Required` and `reconcile_ops=[...]` on non-repeatable writes.
2. Add your business tables in `sqlite_store/store.mbt` alongside `webbit_idempotency_receipts` (keep `PRAGMA user_version` owned by your app migrations).
3. Keep per-record ACL checks in `bind(..., authorize=...)` so revoked principals cannot replay historical receipts.
4. Use `TestHarness::new(..., idempotency=store)` to verify three-transport replay parity directly against your real store, and run `@tk.check_idempotency_store_conformance`.
5. Keep `RuntimeObserver::on_event` synchronous and O(1) memory, serve via `serve_graceful(on_shutdown=...)`, and pass the `SIGKILL` + `SIGTERM` suite before deployment.

## License

Apache-2.0. See [LICENSE](LICENSE).
