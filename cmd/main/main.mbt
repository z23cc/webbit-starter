///|
struct RuntimeStatsObserver {
  mut http_connections_opened : Int32
  mut http_connections_closed : Int32
  mut http_requests_completed : Int32
  mut http_timeouts : Int32
  mut http_shutdowns_completed : Int32
  mut stdio_frames_rejected : Int32
  mut stdio_requests_busy : Int32
  mut stdio_requests_cancelled : Int32
  mut stdio_backpressure : Int32
}

///|
fn RuntimeStatsObserver::new() -> RuntimeStatsObserver {
  {
    http_connections_opened: 0,
    http_connections_closed: 0,
    http_requests_completed: 0,
    http_timeouts: 0,
    http_shutdowns_completed: 0,
    stdio_frames_rejected: 0,
    stdio_requests_busy: 0,
    stdio_requests_cancelled: 0,
    stdio_backpressure: 0,
  }
}

///|
impl @rt.RuntimeObserver for RuntimeStatsObserver with fn on_event(self, event) {
  match event {
    HttpConnectionOpened(..) => self.http_connections_opened += 1
    HttpConnectionClosed(..) => self.http_connections_closed += 1
    HttpRequestCompleted(..) => self.http_requests_completed += 1
    HttpRequestTimedOut(..) => self.http_timeouts += 1
    HttpShutdownStarted(..) => ()
    HttpShutdownCompleted(..) => self.http_shutdowns_completed += 1
    StdioFrameRejected(..) => self.stdio_frames_rejected += 1
    StdioRequestBusy(..) => self.stdio_requests_busy += 1
    StdioRequestCancelled => self.stdio_requests_cancelled += 1
    StdioBackpressure(..) => self.stdio_backpressure += 1
  }
}

///|
fn RuntimeStatsObserver::to_json_line(self : RuntimeStatsObserver) -> String {
  "{\"runtime_stats\":{\"http_connections_opened\":\{self.http_connections_opened},\"http_connections_closed\":\{self.http_connections_closed},\"http_requests_completed\":\{self.http_requests_completed},\"http_timeouts\":\{self.http_timeouts},\"http_shutdowns_completed\":\{self.http_shutdowns_completed},\"stdio_frames_rejected\":\{self.stdio_frames_rejected},\"stdio_requests_busy\":\{self.stdio_requests_busy},\"stdio_requests_cancelled\":\{self.stdio_requests_cancelled},\"stdio_backpressure\":\{self.stdio_backpressure}}}\n"
}

///|
struct BearerAuth {
  editor : @wb.Identity
  admin : @wb.Identity
}

///|
impl @wb.Authenticator for BearerAuth with fn authenticate(self, input) {
  match input.headers_all("authorization") {
    [] => Anonymous
    ["Bearer flag-editor-token"] => Authenticated(self.editor, via=Bearer)
    ["Bearer flag-admin-token"] => Authenticated(self.admin, via=Bearer)
    _ => Invalid(@wb.PolicyError::Unauthenticated("invalid bearer token"))
  }
}

///|
fn parse_nonneg_int32(s : String) -> Int32? {
  if s.is_empty() {
    return None
  }
  let mut acc : Int32 = 0
  for ch in s {
    let code = ch.to_int()
    if code < '0'.to_int() || code > '9'.to_int() {
      return None
    }
    acc = acc * 10 + (code - '0'.to_int())
  }
  Some(acc)
}

///|
fn parse_scopes(csv : String) -> Array[String] {
  let scopes : Array[String] = []
  for part in csv.split(",") {
    let trimmed = part.trim().to_owned()
    if !trimmed.is_empty() {
      scopes.push(trimmed)
    }
  }
  scopes
}

///|
async fn main {
  let args = @env.args()
  let mut mode = "http"
  let mut db_path = ""
  let mut addr = "127.0.0.1:0"
  let mut subject = "editor"
  let mut tenant = "acme"
  let mut scopes = ["flags:read", "flags:write"]
  let mut progressive_threshold : Int32? = None
  let mut report_stats = false

  let mut i = 1
  while i < args.length() {
    match args[i] {
      "--stdio" => mode = "stdio"
      "--http" => mode = "http"
      "--db" =>
        if i + 1 < args.length() {
          db_path = args[i + 1]
          i += 1
        }
      "--addr" =>
        if i + 1 < args.length() {
          addr = args[i + 1]
          i += 1
        }
      "--subject" =>
        if i + 1 < args.length() {
          subject = args[i + 1]
          i += 1
        }
      "--tenant" =>
        if i + 1 < args.length() {
          tenant = args[i + 1]
          i += 1
        }
      "--scopes" =>
        if i + 1 < args.length() {
          scopes = parse_scopes(args[i + 1])
          i += 1
        }
      "--progressive-threshold" =>
        if i + 1 < args.length() {
          progressive_threshold = parse_nonneg_int32(args[i + 1])
          i += 1
        }
      "--report-stats" => report_stats = true
      _ => ()
    }
    i += 1
  }

  guard !db_path.is_empty() && db_path != ":memory:" else {
    fail(
      "Usage: flagdesk-starter (--http | --stdio) --db <SQLITE_FILE> [--addr 127.0.0.1:0]",
    )
  }

  let store = @db.FlagSqliteStore::open(db_path, now_ms=@async.now)
  let app = @srv.flagdesk_app()
  let deps = @wb.RuntimeDeps::new(
    idempotency=store as &@wb.IdempotencyStore,
    replay_ttl_ms=0,
  )
  let exposure : @wb.ExposureMode = match progressive_threshold {
    Some(threshold) => Progressive(threshold~)
    None => Direct
  }
  let mcp = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(
      server_info=@wb.ServerInfo::new(name="webbit-starter", version="0.5.0"),
      exposure~,
      deps~,
    ),
  )
  let observer = RuntimeStatsObserver::new()

  if mode == "stdio" {
    let identity = @wb.Identity::new(subject~, tenant~, scopes~)
    @rt.serve_stdio(
      @wb.StdioSession::new(mcp, identity~),
      store,
      config=@rt.StdioServerConfig::new(
        observer=observer as &@rt.RuntimeObserver,
      ),
    )
    if report_stats {
      @stdio.stderr.write(@utf8.encode(observer.to_json_line()))
    }
  } else {
    let auth : BearerAuth = {
      editor: @wb.Identity::new(subject="editor", tenant="acme", scopes=[
        "flags:read", "flags:write",
      ]),
      admin: @wb.Identity::new(subject="admin", tenant="acme", scopes=[
        "flags:read", "flags:write", "flags:admin",
      ]),
    }
    let discovery = @wb.DiscoveryConfig::new(
      title="FlagDesk Starter",
      version="0.5.0",
      description="Persistent SQLite feature flag & release gate starter.",
    )
    let router = @wb.Router::new(
      app,
      authenticator=auth as &@wb.Authenticator,
      config=@wb.RouterConfig::new(
        discovery~,
        deps~,
        mcp_mount=mcp.http_mount(),
      ),
    )
    let listener = @rt.NativeHttpServer::bind(
      router,
      store,
      addr~,
      config=@rt.HttpServerConfig::new(
        observer=observer as &@rt.RuntimeObserver,
      ),
    )
    defer listener.close()
    @stdio.stderr.write(
      @utf8.encode("Listening on http://127.0.0.1:\{listener.port()}\n"),
    )
    listener.serve_graceful(on_shutdown=() => {
      if report_stats {
        @async.protect_from_cancel(() => {
          @stdio.stderr.write(@utf8.encode(observer.to_json_line())) catch {
            _ => ()
          }
        })
      }
    })
  }
}
