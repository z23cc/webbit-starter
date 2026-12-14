///|
struct PendingTx {
  db : SqliteDb
  lease : @wb.ReplayLease
  digest : String
  ttl_ms : Int64
}

///|
/// Single-database SQLite store that commits feature-flag mutations and Webbit
/// idempotency receipts atomically in one `BEGIN IMMEDIATE` transaction.
/// Uses exact byte-length UTF-8/BLOB binding (safe with embedded NUL bytes) and
/// never modifies `PRAGMA user_version`.
pub struct FlagSqliteStore {
  path : String
  now_ms : () -> Int64
  mut pending : PendingTx?
}

///|
pub fn FlagSqliteStore::open(
  path : String,
  now_ms~ : () -> Int64,
) -> FlagSqliteStore raise @api.FlagError {
  let db = open_db(path)
  defer wb_sqlite_close(db)
  exec_sql(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;")
  let ddl =
    #|BEGIN IMMEDIATE;
    #|CREATE TABLE IF NOT EXISTS webbit_idempotency_meta(
    #|  meta_key TEXT PRIMARY KEY,
    #|  meta_value TEXT NOT NULL
    #|);
    #|INSERT OR IGNORE INTO webbit_idempotency_meta VALUES ('schema_version', '1');
    #|CREATE TABLE IF NOT EXISTS webbit_idempotency_receipts(
    #|  tenant TEXT NOT NULL,
    #|  subject TEXT NOT NULL,
    #|  op TEXT NOT NULL,
    #|  key BLOB NOT NULL,
    #|  digest TEXT NOT NULL,
    #|  outcome TEXT NOT NULL,
    #|  expires_at_ms INTEGER NOT NULL,
    #|  PRIMARY KEY(tenant, subject, op, key)
    #|);
    #|CREATE TABLE IF NOT EXISTS flags(
    #|  key TEXT PRIMARY KEY,
    #|  env TEXT NOT NULL,
    #|  enabled INTEGER NOT NULL,
    #|  rollout_pct INTEGER NOT NULL CHECK(rollout_pct >= 0 AND rollout_pct <= 100),
    #|  description TEXT NOT NULL,
    #|  owner TEXT NOT NULL,
    #|  revision INTEGER NOT NULL CHECK(revision >= 1)
    #|);
    #|CREATE TABLE IF NOT EXISTS flag_acl(
    #|  subject TEXT NOT NULL,
    #|  flag_key TEXT NOT NULL,
    #|  allowed INTEGER NOT NULL,
    #|  PRIMARY KEY(subject, flag_key)
    #|);
    #|INSERT OR IGNORE INTO flags VALUES
    #|  ('checkout_v2','prod',1,25,'Gradual rollout of checkout v2','payments-team',1),
    #|  ('dark_mode','staging',1,100,'Dark theme across workspace','design-sys',1),
    #|  ('new_search','dev',0,0,'Experimental vector search','search-team',1);
    #|COMMIT;
  exec_sql(db, ddl)
  { path, now_ms, pending: None, }
}

///|
fn scope_params(scope : @wb.ReplayScope) -> Array[SqlParam] {
  [
    Text(scope.tenant),
    Text(scope.subject),
    Text(scope.op_name),
    Blob(@utf8.encode(scope.key)),
  ]
}

///|
pub impl @wb.IdempotencyStore for FlagSqliteStore with fn begin(
  self,
  scope,
  digest,
  ttl_ms,
) {
  guard self.pending is None else { raise @api.FlagError::StorageUnavailable }
  let db = open_db(self.path)
  defer (if self.pending is None { wb_sqlite_close(db) })
  exec_sql(db, "BEGIN IMMEDIATE")
  let now = (self.now_ms)()
  let lookup =
    #|SELECT hex(randomblob(16)), digest, outcome, expires_at_ms
    #|FROM (SELECT 1)
    #|LEFT JOIN webbit_idempotency_receipts
    #|  ON tenant=? AND subject=? AND op=? AND key=?
  let stmt = prepare_stmt(db, lookup, scope_params(scope))
  defer wb_sqlite_finalize(stmt)
  guard wb_sqlite_step(stmt) == SQLITE_ROW else {
    raise @api.FlagError::StorageUnavailable
  }
  let token = col_text(stmt, 0)
  if wb_sqlite_column_type(stmt, 1) != SQLITE_NULL {
    let saved_digest = col_text(stmt, 1)
    let saved_outcome = col_text(stmt, 2)
    let expires_at = wb_sqlite_column_int64(stmt, 3)
    if expires_at > 0L && now >= expires_at {
      // Completed receipt expired: delete it and re-claim cleanly.
      let del = prepare_stmt(
        db,
        "DELETE FROM webbit_idempotency_receipts WHERE tenant=? AND subject=? AND op=? AND key=?",
        scope_params(scope),
      )
      defer wb_sqlite_finalize(del)
      guard wb_sqlite_step(del) == SQLITE_DONE else {
        raise @api.FlagError::StorageUnavailable
      }
    } else if saved_digest != digest {
      return DigestMismatch
    } else {
      let parsed = @json.parse(saved_outcome) catch {
        _ => raise @api.FlagError::StorageUnavailable
      }
      let outcome : @wb.ReplayOutcome = match parsed {
        { "ok": value, .. } => Succeeded(value)
        { "violation": true, .. } => OutputContractViolation
        _ => raise @api.FlagError::StorageUnavailable
      }
      return Replay(@wb.StoredReplay::new(digest_sha256=digest, outcome~))
    }
  }
  let lease = @wb.ReplayLease::new(scope~, token~)
  let ttl = if ttl_ms > 0 { ttl_ms.to_int64() } else { 0L }
  self.pending = Some({ db, lease, digest, ttl_ms: ttl, })
  Claimed(lease)
}

///|
pub impl @wb.IdempotencyStore for FlagSqliteStore with fn complete(
  self,
  lease,
  stored,
) {
  guard self.pending is Some(tx) &&
    tx.lease == lease &&
    tx.digest == stored.digest_sha256 else {
    raise @api.FlagError::StorageUnavailable
  }
  self.pending = None
  defer wb_sqlite_close(tx.db)
  guard wb_sqlite_get_autocommit(tx.db) == 0 else {
    raise @api.FlagError::StorageUnavailable
  }
  let encoded : Json = match stored.outcome {
    Succeeded(v) => { "ok": v }
    OutputContractViolation => { "violation": true }
  }
  let expires_at = if tx.ttl_ms > 0L { (self.now_ms)() + tx.ttl_ms } else { 0L }
  let params = scope_params(tx.lease.scope)
  params.push(Text(tx.digest))
  params.push(Text(encoded.stringify()))
  params.push(Int64(expires_at))
  let ins = prepare_stmt(
    tx.db,
    "INSERT INTO webbit_idempotency_receipts(tenant,subject,op,key,digest,outcome,expires_at_ms) VALUES(?,?,?,?,?,?,?)",
    params,
  )
  defer wb_sqlite_finalize(ins)
  guard wb_sqlite_step(ins) == SQLITE_DONE && wb_sqlite_changes(tx.db) == 1 else {
    raise @api.FlagError::StorageUnavailable
  }
  exec_sql(tx.db, "COMMIT")
}

///|
pub impl @wb.IdempotencyStore for FlagSqliteStore with fn abort(self, lease) {
  guard self.pending is Some(tx) && tx.lease == lease else {
    raise @api.FlagError::StorageUnavailable
  }
  self.pending = None
  defer wb_sqlite_close(tx.db)
  exec_sql(tx.db, "ROLLBACK")
}

///|
pub impl @wb.IdempotencyStore for FlagSqliteStore with fn abandon(self, lease) {
  // All mutations of this single-database store stay inside the uncommitted
  // SQLite transaction until `complete` runs `COMMIT`. Rolling back and closing
  // guarantees no local mutation persisted and immediately frees the write lock.
  if self.pending is Some(tx) && tx.lease == lease {
    self.pending = None
    defer wb_sqlite_close(tx.db)
    ignore(wb_sqlite_exec(tx.db, @utf8.encode("ROLLBACK")))
  }
}

///|
fn parse_env(raw : String) -> @api.FlagEnv raise @api.FlagError {
  match raw {
    "dev" => Dev
    "staging" => Staging
    "prod" => Prod
    _ => raise @api.FlagError::StorageUnavailable
  }
}

///|
fn env_to_str(env : @api.FlagEnv) -> String {
  match env {
    Dev => "dev"
    Staging => "staging"
    Prod => "prod"
  }
}

///|
fn row_to_flag(stmt : SqliteStmt) -> @api.FlagView raise @api.FlagError {
  {
    key: col_text(stmt, 0),
    env: parse_env(col_text(stmt, 1)),
    enabled: wb_sqlite_column_int(stmt, 2) != 0,
    rollout_pct: wb_sqlite_column_int(stmt, 3),
    description: col_text(stmt, 4),
    owner: col_text(stmt, 5),
    revision: wb_sqlite_column_int(stmt, 6),
  }
}

///|
fn active_tx_db(
  self : FlagSqliteStore,
  p : @wb.Principal,
) -> SqliteDb raise @api.FlagError {
  guard self.pending is Some(tx) &&
    tx.lease.is_active() &&
    tx.lease.scope.tenant == p.tenant &&
    tx.lease.scope.subject == p.subject &&
    wb_sqlite_get_autocommit(tx.db) == 0 else {
    raise @api.FlagError::StorageUnavailable
  }
  tx.db
}

///|
fn read_flag_on(
  db : SqliteDb,
  key : String,
) -> @api.FlagView? raise @api.FlagError {
  let stmt = prepare_stmt(
    db,
    "SELECT key, env, enabled, rollout_pct, description, owner, revision FROM flags WHERE key=?",
    [Text(key)],
  )
  defer wb_sqlite_finalize(stmt)
  let rc = wb_sqlite_step(stmt)
  if rc == SQLITE_DONE {
    return None
  }
  guard rc == SQLITE_ROW else { raise @api.FlagError::StorageUnavailable }
  Some(row_to_flag(stmt))
}

///|
pub fn FlagSqliteStore::set_acl(
  self : FlagSqliteStore,
  subject : String,
  flag_key : String,
  allowed : Bool,
) -> Unit raise @api.FlagError {
  let db = open_db(self.path)
  defer wb_sqlite_close(db)
  let stmt = prepare_stmt(
    db,
    "INSERT INTO flag_acl(subject, flag_key, allowed) VALUES(?, ?, ?) ON CONFLICT(subject, flag_key) DO UPDATE SET allowed=excluded.allowed",
    [Text(subject), Text(flag_key), Int(if allowed { 1 } else { 0 })],
  )
  defer wb_sqlite_finalize(stmt)
  guard wb_sqlite_step(stmt) == SQLITE_DONE else {
    raise @api.FlagError::StorageUnavailable
  }
}

///|
pub fn FlagSqliteStore::is_allowed(
  self : FlagSqliteStore,
  subject : String,
  flag_key : String,
) -> Bool raise @api.FlagError {
  let db = open_db(self.path)
  defer wb_sqlite_close(db)
  let stmt = prepare_stmt(
    db,
    "SELECT allowed FROM flag_acl WHERE subject=? AND flag_key=?",
    [Text(subject), Text(flag_key)],
  )
  defer wb_sqlite_finalize(stmt)
  let rc = wb_sqlite_step(stmt)
  if rc == SQLITE_DONE {
    return true
  }
  guard rc == SQLITE_ROW else { raise @api.FlagError::StorageUnavailable }
  wb_sqlite_column_int(stmt, 0) != 0
}

///|
pub fn FlagSqliteStore::list_flags(
  self : FlagSqliteStore,
  input : @api.ListFlagsInput,
) -> @api.ListFlagsOutput raise @api.FlagError {
  let db = open_db(self.path)
  defer wb_sqlite_close(db)
  let stmt = prepare_stmt(
    db,
    "SELECT key, env, enabled, rollout_pct, description, owner, revision FROM flags ORDER BY key ASC",
    [],
  )
  defer wb_sqlite_finalize(stmt)
  let items : Array[@api.FlagView] = []
  while true {
    let rc = wb_sqlite_step(stmt)
    if rc == SQLITE_DONE {
      break
    }
    guard rc == SQLITE_ROW else { raise @api.FlagError::StorageUnavailable }
    let flag = row_to_flag(stmt)
    if input.env is Some(env) && flag.env != env {
      continue
    }
    if input.enabled is Some(enabled) && flag.enabled != enabled {
      continue
    }
    items.push(flag)
  }
  { items, }
}

///|
pub fn FlagSqliteStore::get_flag(
  self : FlagSqliteStore,
  key : String,
) -> @api.FlagView raise @api.FlagError {
  let db = open_db(self.path)
  defer wb_sqlite_close(db)
  match read_flag_on(db, key) {
    Some(flag) => flag
    None => raise @api.FlagError::NotFound(key~)
  }
}

///|
pub fn FlagSqliteStore::create_flag(
  self : FlagSqliteStore,
  p : @wb.Principal,
  input : @api.CreateFlagInput,
) -> @api.FlagView raise @api.FlagError {
  let db = active_tx_db(self, p)
  if read_flag_on(db, input.key) is Some(_) {
    raise @api.FlagError::AlreadyExists(key=input.key)
  }
  let stmt = prepare_stmt(
    db,
    "INSERT INTO flags(key, env, enabled, rollout_pct, description, owner, revision) VALUES(?, ?, ?, ?, ?, ?, 1)",
    [
      Text(input.key),
      Text(env_to_str(input.env)),
      Int(if input.enabled { 1 } else { 0 }),
      Int(input.rollout_pct),
      Text(input.description),
      Text(input.owner),
    ],
  )
  defer wb_sqlite_finalize(stmt)
  guard wb_sqlite_step(stmt) == SQLITE_DONE && wb_sqlite_changes(db) == 1 else {
    raise @api.FlagError::StorageUnavailable
  }
  {
    key: input.key,
    env: input.env,
    enabled: input.enabled,
    rollout_pct: input.rollout_pct,
    description: input.description,
    owner: input.owner,
    revision: 1,
  }
}

///|
pub fn FlagSqliteStore::update_flag(
  self : FlagSqliteStore,
  p : @wb.Principal,
  input : @api.UpdateFlagInput,
) -> @api.FlagView raise @api.FlagError {
  let db = active_tx_db(self, p)
  let current = match read_flag_on(db, input.key) {
    Some(flag) => flag
    None => raise @api.FlagError::NotFound(key=input.key)
  }
  if input.expected_revision is Some(expected) && expected != current.revision {
    raise @api.FlagError::RevisionConflict(
      key=input.key,
      expected~,
      actual=current.revision,
    )
  }
  if current.env == Prod &&
    input.enabled &&
    input.rollout_pct == 100 &&
    input.change_ticket is None {
    raise @api.FlagError::ProdTicketRequired(key=input.key)
  }
  let next_desc = input.description.unwrap_or(current.description)
  let next_rev = current.revision + 1
  let stmt = prepare_stmt(
    db,
    "UPDATE flags SET enabled=?, rollout_pct=?, description=?, revision=? WHERE key=?",
    [
      Int(if input.enabled { 1 } else { 0 }),
      Int(input.rollout_pct),
      Text(next_desc),
      Int(next_rev),
      Text(input.key),
    ],
  )
  defer wb_sqlite_finalize(stmt)
  guard wb_sqlite_step(stmt) == SQLITE_DONE && wb_sqlite_changes(db) == 1 else {
    raise @api.FlagError::StorageUnavailable
  }
  {
    ..current,
    enabled: input.enabled,
    rollout_pct: input.rollout_pct,
    description: next_desc,
    revision: next_rev,
  }
}

///|
pub fn FlagSqliteStore::delete_flag(
  self : FlagSqliteStore,
  p : @wb.Principal,
  key : String,
) -> @api.DeleteFlagOutput raise @api.FlagError {
  let db = active_tx_db(self, p)
  let current = match read_flag_on(db, key) {
    Some(flag) => flag
    None => raise @api.FlagError::NotFound(key~)
  }
  let stmt = prepare_stmt(db, "DELETE FROM flags WHERE key=?", [Text(key)])
  defer wb_sqlite_finalize(stmt)
  guard wb_sqlite_step(stmt) == SQLITE_DONE && wb_sqlite_changes(db) == 1 else {
    raise @api.FlagError::StorageUnavailable
  }
  { deleted_key: current.key, final_revision: current.revision, }
}
