---
name: webbit
description: Author, test, and verify MoonBit Agent-First HTTP + MCP services with z23cc/webbit@0.4.0, z23cc/webbit_native@0.4.0, and optional z23cc/webbit_browser@0.1.1. Use when building MoonBit APIs, MCP servers, persistent keyed writes, or WebMCP forms with Webbit.
---

# Webbit 0.4 Authoring Skill

Canonical, first-pass-compiling recipe for MoonBit Agent-First HTTP + MCP services (`moonc v1.0.0-rc2`).
For extended walkthroughs in `.mooncakes/`, see `z23cc/webbit/README.mbt.md` (**Author one operation**, **Try a keyed write**, **Custom replay stores**) and `z23cc/webbit_native/README.mbt.md` (**Serve the keyed stock example**, **Runtime observability**).

## 1. Module & Package Layout

`moon.mod`:

```text
name = "acme/orders"

version = "0.1.0"

preferred_target = "native"

import {
  "z23cc/webbit@0.4.0",
  "z23cc/webbit_native@0.4.0",
  "moonbitlang/async@0.22.11",
}
```

Add `"z23cc/webbit_browser@0.1.1"` only in browser JS bundles (`supported_targets = "+js"`).

Split every service into three packages:
- `<name>_api_spec/`: pure multi-target (`native` / `js` / `wasm-gc`) DTOs, errors, schemas, and `OpSpec`s. Import **only** `"z23cc/webbit" @wb`. Do not name this package `contract`.
- `server/` (`supported_targets = "+native"`): policies, `@wb.bind`, handlers, custom stores, and tests (`for "wbtest"` for `*_wbtest.mbt` or `for "test"` for `*_test.mbt`).
- `cmd/main/` (`supported_targets = "+native"`, `pkgtype(kind: "executable")`): native HTTP/1.1 + STDIO MCP entrypoint.

## 2. Minimal Compiling Skeleton

### Spec (`<name>_api_spec/spec.mbt`)

```moonbit
///|
#derive(Debug, Eq, ToJson, FromJson)
pub(all) enum Tier {
  Free
  Pro
}

///|
#derive(Debug, Eq)
pub(all) struct TakeInput {
  account_id : String
  amount : Int32
  reason : String?
}

///|
#derive(Debug, Eq)
pub(all) struct AccountView {
  account_id : String
  remaining : Int32
  tier : Tier
}

///|
#derive(Debug, Eq)
pub(all) suberror OrderError {
  NotFound
  Insufficient
  BadReason
  BillingUncertain
}

///|
pub impl @wb.IntoFault for OrderError with fn fault(self) {
  match self {
    NotFound =>
      @wb.Fault::not_found(
        code="orders.not_found",
        message="Account not found",
        hint="Check the account_id.",
      )
    Insufficient =>
      @wb.Fault::conflict(
        code="orders.insufficient",
        message="Not enough credits",
        pointer="/amount",
        hint="Inspect remaining balance via orders_get.",
        suggested_ops=["orders_get"],
      )
    BadReason =>
      @wb.Fault::validation(
        [{ pointer: "/reason", code: "orders.bad_reason", message: "Invalid reason" }],
        code="orders.bad_reason",
        message="Invalid reason",
        hint="Check account status via orders_get.",
        suggested_ops=["orders_get"],
      )
    BillingUncertain =>
      @wb.Fault::outcome_unknown(
        code="orders.billing_uncertain",
        message="Upstream billing timed out after possible commit",
        suggested_ops=["orders_get"],
      )
  }
}

///|
pub fn take_spec() -> @wb.OpSpec[TakeInput, AccountView, OrderError] {
  let tier_schema = @wb.enum_str([("free", Tier::Free), ("pro", Tier::Pro)])
  @wb.OpSpec::new(
    name="orders_take",
    summary="Deduct credits from an account",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input=@wb.record(
      account_id => amount => reason => TakeInput::{ account_id, amount, reason, },
      b => {
        b
        .req("account_id", @wb.string(min_len=1), v => v.account_id)
        .req("amount", @wb.int(min=1), v => v.amount)
        .opt("reason", @wb.string(max_len=80), v => v.reason)
      },
    ),
    output=@wb.record(
      account_id => remaining => tier => AccountView::{ account_id, remaining, tier, },
      b => {
        b
        .req("account_id", @wb.string(min_len=1), v => v.account_id)
        .req("remaining", @wb.int(min=0), v => v.remaining)
        .req("tier", tier_schema, v => v.tier)
      },
    ),
    http=@wb.HttpBind::new(Post, "/accounts/{account_id}/take"),
    mcp=@wb.McpBind::default(),
    input_samples=[{ account_id: "acct-1", amount: 2, reason: Some("api") }],
    output_samples=[{ account_id: "acct-1", remaining: 8, tier: Pro }],
    error_samples=[NotFound, Insufficient, BadReason, BillingUncertain],
    reconcile_ops=["orders_get"],
  )
}
```

### Server Policy, Pre-Replay ACL & Wiring (`server/app.mbt`)

```moonbit
///|
pub fn build_app() -> @wb.App[Env] {
  let app : @wb.App[Env] = @wb.App::new()
  // Policy::require_scopes injects Principal (NOT Env); use Policy::authenticated to pass Env!
  let write_policy = @wb.Policy::authenticated(
    scopes=["orders:write"],
    grant=(env, principal) => (env, principal),
  )
  app.add(
    @wb.bind(
      @api.take_spec(),
      write_policy,
      // Runs after input decode + grant and BEFORE IdempotencyStore::begin
      // so revoked principals cannot replay cached receipts for that record.
      authorize=(cap, input) => {
        let (env, principal) = cap
        if !env.can_access(principal.identity.subject, input.account_id) {
          raise @wb.PolicyError::Forbidden("account access revoked")
        }
      },
      (cap, input) => {
        let (env, _) = cap
        env.take(input)
      },
    ),
  )
  app
}
```

### Dual-Mode Entrypoint (`cmd/main/main.mbt`)

```moonbit
///|
struct StatsObserver {
  mut http_requests : Int32
}

///|
impl @rt.RuntimeObserver for StatsObserver with fn on_event(self, event) {
  match event {
    HttpRequestCompleted(..) => self.http_requests += 1
    _ => ()
  }
}

// HTTP:
// let deps = @wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore)
// let mcp = @wb.McpServer::new(app, config=@wb.McpConfig::new(deps~))
// let router = @wb.Router::new(
//   app,
//   authenticator=auth as &@wb.Authenticator,
//   config=@wb.RouterConfig::new(deps~, mcp_mount=mcp.http_mount()),
// )
// let server = @rt.NativeHttpServer::bind(
//   router, env, addr="127.0.0.1:0",
//   config=@rt.HttpServerConfig::new(observer=obs as &@rt.RuntimeObserver),
// )
// defer server.close()
// // Use serve_graceful so SIGINT/SIGTERM triggers bounded shutdown_grace_ms drain
// // and flushes metrics/logs in on_shutdown (protected from cancellation):
// server.serve_graceful(on_shutdown=() => {
//   @stdio.stderr.write(@utf8.encode("requests=\{obs.http_requests}\n"))
// })
//
// STDIO:
// @rt.serve_stdio(
//   @wb.StdioSession::new(mcp, identity~),
//   env,
//   config=@rt.StdioServerConfig::new(observer=obs as &@rt.RuntimeObserver),
// )
```

Keep `RuntimeObserver::on_event` synchronous, O(1) memory, non-blocking, and panic-free.

## 3. Critical Authorization, Write-Safety & Store Rules

1. **Object-shaped inputs & distinct samples**: Use `@wb.empty_object()` when parameterless; every `{param}` in `HttpBind::new` must be a top-level scalar field of `input`. Give same-typed fields distinct values in samples so strict verify detects field swaps.
2. **`idempotent=true` vs `replay=Required`**: `idempotent=true` describes safety *without* a key; it does NOT activate replay storage. Use `effect=Mutating, idempotent=false, replay=Required` for non-repeatable writes.
3. **Uncertain writes (`Fault::outcome_unknown` & `reconcile_ops`)**: Normal domain errors call `IdempotencyStore::abort` and release the replay key. When an external write times out after possible commit, return `@wb.Fault::outcome_unknown(...)` (`write_outcome=Unknown`). The kernel skips `abort`, clears `lease.active`, invokes `abandon(lease)`, and retains the claim as `Uncertain`. Set `reconcile_ops=["..."]` on `OpSpec::new` (or put `suggested_ops` on an `OutcomeUnknown` error sample) so `idempotency.outcome_unknown` and `idempotency.settle_failed` automatically preserve the agent's recovery hints.
4. **Custom & persistent `IdempotencyStore` (`abandon(lease) nocancel`)**:
   - Do not ship `MemoryIdempotencyStore` for durable writes that must survive restarts.
   - Implement `pub impl @wb.IdempotencyStore for MyStore with fn abandon(self, lease) { ... }` (`nocancel`) to immediately close/roll back uncommitted local DB handles or locks on cancellation or `OutcomeUnknown`.
   - Release the replay key inside `abandon` **only** when a single local DB transaction atomically covered *all* side effects and physically rolled back.
   - Bind keys with exact byte length (`BLOB` / `Bytes::length()`), never C NUL-terminated strings; never hijack `PRAGMA user_version`.

## 4. Built-In Fault Reference

| Trigger | HTTP Status | `code` | Notes |
| --- | --- | --- | --- |
| `PolicyError::Unauthenticated(_)` | `401` | `auth.unauthorized` | Missing or invalid credentials |
| `PolicyError::Forbidden(_)` | `403` | `auth.forbidden` | Missing scope or `authorize` rejected (blocks cached replay too) |
| Schema validation / `Fault::validation` | `422` | `input.invalid` (or custom) | Carries `field_errors` & optional `suggested_ops` |
| Missing key on `replay=Required` | `422` | `idempotency.key_required` | Rejected before handler runs |
| Same key, different input digest | `409` | `idempotency.digest_mismatch` | `retryable=false` |
| Live concurrent execution | `409` | `idempotency.in_flight` | Retry after advertised interval |
| `Fault::outcome_unknown(...)` / unresolved claim | `409` | `idempotency.outcome_unknown` (or custom) | `retryable=false`, `write_outcome=Unknown`; stop retrying & reconcile |
| Store capacity full | `503` | `idempotency.capacity_exhausted` | `retryable=false` |

## 5. Testing Recipes (Zero-Guesswork)

- **`TestHarness::new` accepts optional `idempotency? : &@wb.IdempotencyStore` (0.4.0)**:
  - Omit `idempotency` to use its built-in `MemoryIdempotencyStore` (`h.store`), or pass `idempotency=custom_store as &@wb.IdempotencyStore` so `h.http_call(...)` (`Ok(status, val)`), `h.mcp_http_call(...)` (`ToolOk(val)`), `h.mcp_stdio_call(...)`, `h.call(...)`, and `@tk.check_three_transport_replay_parity(...)` all run against your real custom/persistent store.
  - Inspect `h.trace.events` (`ev.tenant == Some("...")`) and `h.verify(strict=true) == []`.
- **Store conformance suite**:
  ```moonbit
  let clock = @tk.VirtualClock::new(start_ms=10_000L)
  assert_eq(
    @tk.check_idempotency_store_conformance(
      store as &@wb.IdempotencyStore,
      advance_ms=ms => clock.advance(ms),
      releases_on_local_rollback=false, // set true ONLY for single-DB atomic rollback stores
    ),
    None,
  )
  ```
- **Live HTTP `RuntimeObserver` test** (add `"moonbitlang/async/http" @ahttp` and `"z23cc/webbit_native/runtime" @rt` under `for "wbtest"`):
  ```moonbit
  let obs = @rt.MemoryRuntimeObserver::new()
  let server = @rt.NativeHttpServer::bind(
    router, env, addr="127.0.0.1:0",
    config=@rt.HttpServerConfig::new(shutdown_grace_ms=500, observer=obs as &@rt.RuntimeObserver),
  )
  let port = server.port()
  @async.with_task_group(group => {
    let srv = group.spawn(() => server.serve())
    let (resp, _) = @ahttp.get("http://127.0.0.1:\{port}/accounts/acct-1", headers={ "Authorization": "Bearer tok" })
    assert_eq(resp.code, 200)
    server.close()
    srv.wait()
  })
  assert_true(obs.events.iter().any(e => e is HttpConnectionOpened(..)))
  assert_true(obs.events.iter().any(e => e is HttpRequestCompleted(status=200, ..)))
  assert_true(obs.events.iter().any(e => e is HttpShutdownCompleted(forced=false)))
  ```

## 6. Strict `--deny-warn` & MoonBit 1.0-rc2 Traps

- **Empty Map**: `{}` is a hard error (`ambiguous_braces`); always write `Map([])`.
- **Boolean negation**: `not(expr)` is deprecated and fails `--deny-warn`; always write `!expr`.
- **Trait impl visibility**: Trait implementations on `pub` types (e.g., `IntoFault`, `IdempotencyStore`, `Authenticator`, `RuntimeObserver`) MUST use `pub impl ... with fn ...`, otherwise `--deny-warn` rejects them as `unused_value`.
- **No `pub typealias`**: Not valid syntax on MoonBit 1.0-rc2.
- **Unused `mut` / unused imports / unused private helpers**: All fail `--deny-warn`. Keep public app entrypoints `pub`.
- **Library link flags**: Whenever a library `moon.pkg` sets `options(link: ...)`, also declare `pkgtype(kind: "library")`.
- **Modern stdlib & async**: Use `StringBuilder()`, `.trim().to_owned()`, `#derive(Debug, Eq)`, `///|` block separators, arrow lambdas `(a, b) => ...`, and `defer`/`errdefer` + `nocancel` cleanup (no `try?`, no fragile catch-all). `moon fmt` may strip redundant package aliases in `moon.pkg`.
- **Publishing with external deps**: Run `moon publish` without `--frozen` so Moon's extracted-package check can sync `.mooncakes/`.

## 7. Mandatory Verification Gate

```sh
moon update
moon check --deny-warn --target native
moon check --deny-warn --target js <name>_api_spec
moon check --deny-warn --target wasm-gc <name>_api_spec
moon test --verbose --deny-warn --target native server
moon build --deny-warn --target native cmd/main
```

For persistent services, also run a crash-recovery check (`HTTP write -> SIGKILL -> MCP STDIO replay -> HTTP/Streamable HTTP replay`) and, on macOS with C FFI stores, verify under `DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib`.
