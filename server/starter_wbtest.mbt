///|
struct StarterTestAuth {
  editor : @wb.Identity
}

///|
impl @wb.Authenticator for StarterTestAuth with fn authenticate(self, input) {
  match input.headers_all("authorization") {
    [] => Anonymous
    ["Bearer test-editor"] => Authenticated(self.editor, via=Bearer)
    _ => Invalid(@wb.PolicyError::Unauthenticated("invalid token"))
  }
}

///|
async test "SQLite store passes v0.4 conformance, NUL-safe keys, A/B revocation, and 3-transport harness parity" {
  let clock = @tk.VirtualClock::new(start_ms=10_000L)
  let db_path = "/tmp/webbit-starter-conformance-\{@async.now()}.sqlite"
  let store = @db.FlagSqliteStore::open(db_path, now_ms=clock.as_fn())

  // 1. Out-of-repo SQLite store passes core testkit conformance suite with 0 core diff.
  assert_eq(
    @tk.check_idempotency_store_conformance(
      store as &@wb.IdempotencyStore,
      advance_ms=ms => clock.advance(ms),
      releases_on_local_rollback=true,
    ),
    None,
  )

  // 2. Embedded NUL byte in idempotency key does not truncate or collide!
  let app = flagdesk_app()
  assert_eq(app.verify(strict=true), [])
  let editor = @wb.Identity::new(subject="alice", tenant="acme", scopes=[
    "flags:read", "flags:write",
  ])
  let principal = @wb.Principal::from_bearer(editor)
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    trace=trace as &@wb.TraceSink,
    replay_ttl_ms=0,
  )
  let nul_key_a = "prefix\u0000flag-a"
  let nul_key_b = "prefix\u0000flag-b"
  let create_a : @api.CreateFlagInput = {
    key: "nul_flag_a",
    env: Dev,
    enabled: true,
    rollout_pct: 10,
    description: "First NUL-keyed flag",
    owner: "qa",
  }
  let create_b : @api.CreateFlagInput = {
    key: "nul_flag_b",
    env: Dev,
    enabled: true,
    rollout_pct: 20,
    description: "Second NUL-keyed flag",
    owner: "qa",
  }
  let res_a = app.call(
    @api.create_flag_spec(),
    store,
    create_a,
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key=nul_key_a),
  )
  assert_true(res_a is Ok(v) && v.key == "nul_flag_a")
  // Different suffix after embedded NUL MUST NOT collide with nul_key_a!
  let res_b = app.call(
    @api.create_flag_spec(),
    store,
    create_b,
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key=nul_key_b),
  )
  assert_true(res_b is Ok(v) && v.key == "nul_flag_b")

  // 3. A/B resource-level revocation blocks cached SQLite replay for flag A while keeping flag B!
  store.set_acl("alice", "nul_flag_a", false)
  let revoked_replay = app.call(
    @api.create_flag_spec(),
    store,
    create_a,
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key=nul_key_a),
  )
  assert_true(revoked_replay is Err(f) && f.http_status() == 403)
  let b_replay = app.call(
    @api.create_flag_spec(),
    store,
    create_b,
    principal~,
    deps~,
    req=@wb.RequestMeta::new(replay_key=nul_key_b),
  )
  assert_true(b_replay is Ok(v) && v.key == "nul_flag_b")

  // 4. TraceEvent records tenant="acme" automatically.
  assert_true(trace.events.iter().all(ev => ev.tenant == Some("acme")))

  // 5. v0.4 TestHarness accepts SQLite store directly for three-transport replay parity!
  let harness = @tk.TestHarness::new(
    app,
    authenticator=({ editor, } : StarterTestAuth) as &@wb.Authenticator,
    idempotency=store as &@wb.IdempotencyStore,
    replay_ttl_ms=0,
  )
  assert_eq(harness.verify(strict=true), [])
  let parity_input : @api.CreateFlagInput = {
    key: "sqlite_parity_flag",
    env: Staging,
    enabled: true,
    rollout_pct: 50,
    description: "Created via TestHarness over real SQLite store",
    owner: "platform",
  }
  let parity = @tk.check_three_transport_replay_parity(
    harness,
    @api.create_flag_spec(),
    store,
    parity_input,
    http_headers=[("authorization", "Bearer test-editor")],
    stdio_identity=editor,
    replay_key="sqlite-harness-parity-1",
    get_mutations=s => {
      s.list_flags({ env: None, enabled: None, }).items.length() catch {
        _ => -1
      }
    },
  )
  assert_true(
    parity is Ok(v) && v.key == "sqlite_parity_flag" && v.revision == 1,
  )
  // Verify v0.4 reconcile_ops metadata is declared on mutating specs.
  assert_eq(@api.create_flag_spec().reconcile_ops, ["flags_get", "flags_list"])
  assert_eq(@api.update_flag_spec().reconcile_ops, ["flags_get"])
}

///|
async test "v0.4 NativeHttpServer RuntimeObserver records live SQLite HTTP lifecycle" {
  let db_path = "/tmp/webbit-starter-observer-\{@async.now()}.sqlite"
  let store = @db.FlagSqliteStore::open(db_path, now_ms=@async.now)
  let app = flagdesk_app()
  let editor = @wb.Identity::new(subject="alice", tenant="acme", scopes=[
    "flags:read", "flags:write",
  ])
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    replay_ttl_ms=0,
  )
  let router = @wb.Router::new(
    app,
    authenticator=({ editor, } : StarterTestAuth) as &@wb.Authenticator,
    config=@wb.RouterConfig::new(deps~),
  )
  let obs = @rt.MemoryRuntimeObserver::new()
  let server = @rt.NativeHttpServer::bind(
    router,
    store,
    addr="127.0.0.1:0",
    config=@rt.HttpServerConfig::new(
      shutdown_grace_ms=500,
      observer=obs as &@rt.RuntimeObserver,
    ),
  )
  let port = server.port()
  @async.with_task_group(group => {
    let srv_task = group.spawn(() => server.serve())
    let (resp, _) = @ahttp.get("http://127.0.0.1:\{port}/flags", headers={
      "Authorization": "Bearer test-editor",
    })
    assert_eq(resp.code, 200)
    server.close()
    srv_task.wait()
  })
  assert_true(
    obs.events.iter().any(e => e is HttpConnectionOpened(active_connections=1)),
  )
  assert_true(
    obs.events
    .iter()
    .any(e => {
      e is HttpRequestCompleted(verb="GET", path="/flags", status=200, ..)
    }),
  )
  assert_true(
    obs.events.iter().any(e => e is HttpShutdownCompleted(forced=false)),
  )
}
