///|
#external
priv type SqliteDb

///|
#external
priv type SqliteStmt

///|
#borrow(path_utf8)
extern "C" fn wb_sqlite_open(
  path_utf8 : Bytes,
  busy_timeout_ms : Int32,
) -> SqliteDb = "wb_sqlite_open"

///|
extern "C" fn wb_sqlite_db_is_null(db : SqliteDb) -> Int32 = "wb_sqlite_db_is_null"

///|
extern "C" fn wb_sqlite_close(db : SqliteDb) -> Unit = "wb_sqlite_close"

///|
#borrow(sql_utf8)
extern "C" fn wb_sqlite_exec(db : SqliteDb, sql_utf8 : Bytes) -> Int32 = "wb_sqlite_exec"

///|
#borrow(sql_utf8)
extern "C" fn wb_sqlite_prepare(db : SqliteDb, sql_utf8 : Bytes) -> SqliteStmt = "wb_sqlite_prepare"

///|
extern "C" fn wb_sqlite_stmt_is_null(stmt : SqliteStmt) -> Int32 = "wb_sqlite_stmt_is_null"

///|
extern "C" fn wb_sqlite_finalize(stmt : SqliteStmt) -> Unit = "wb_sqlite_finalize"

///|
#borrow(val)
extern "C" fn wb_sqlite_bind_text(
  stmt : SqliteStmt,
  idx : Int32,
  val : Bytes,
) -> Int32 = "wb_sqlite_bind_text"

///|
#borrow(val)
extern "C" fn wb_sqlite_bind_blob(
  stmt : SqliteStmt,
  idx : Int32,
  val : Bytes,
) -> Int32 = "wb_sqlite_bind_blob"

///|
extern "C" fn wb_sqlite_bind_int(
  stmt : SqliteStmt,
  idx : Int32,
  val : Int32,
) -> Int32 = "wb_sqlite_bind_int"

///|
extern "C" fn wb_sqlite_bind_int64(
  stmt : SqliteStmt,
  idx : Int32,
  val : Int64,
) -> Int32 = "wb_sqlite_bind_int64"

///|
extern "C" fn wb_sqlite_step(stmt : SqliteStmt) -> Int32 = "wb_sqlite_step"

///|
extern "C" fn wb_sqlite_column_type(stmt : SqliteStmt, col : Int32) -> Int32 = "wb_sqlite_column_type"

///|
extern "C" fn wb_sqlite_column_int(stmt : SqliteStmt, col : Int32) -> Int32 = "wb_sqlite_column_int"

///|
extern "C" fn wb_sqlite_column_int64(stmt : SqliteStmt, col : Int32) -> Int64 = "wb_sqlite_column_int64"

///|
extern "C" fn wb_sqlite_column_bytes_copy(
  stmt : SqliteStmt,
  col : Int32,
) -> Bytes = "wb_sqlite_column_bytes_copy"

///|
extern "C" fn wb_sqlite_changes(db : SqliteDb) -> Int32 = "wb_sqlite_changes"

///|
extern "C" fn wb_sqlite_get_autocommit(db : SqliteDb) -> Int32 = "wb_sqlite_get_autocommit"

///|
const SQLITE_OK : Int32 = 0

///|
const SQLITE_ROW : Int32 = 100

///|
const SQLITE_DONE : Int32 = 101

///|
const SQLITE_NULL : Int32 = 5

///|
priv enum SqlParam {
  Text(String)
  Blob(Bytes)
  Int(Int32)
  Int64(Int64)
}

///|
fn open_db(path : String) -> SqliteDb raise @api.FlagError {
  let db = wb_sqlite_open(@utf8.encode(path), 5000)
  if wb_sqlite_db_is_null(db) != 0 {
    raise @api.FlagError::StorageUnavailable
  }
  db
}

///|
fn exec_sql(db : SqliteDb, sql : String) -> Unit raise @api.FlagError {
  if wb_sqlite_exec(db, @utf8.encode(sql)) != SQLITE_OK {
    raise @api.FlagError::StorageUnavailable
  }
}

///|
fn prepare_stmt(
  db : SqliteDb,
  sql : String,
  params : Array[SqlParam],
) -> SqliteStmt raise @api.FlagError {
  let stmt = wb_sqlite_prepare(db, @utf8.encode(sql))
  if wb_sqlite_stmt_is_null(stmt) != 0 {
    raise @api.FlagError::StorageUnavailable
  }
  for i = 0; i < params.length(); i = i + 1 {
    let idx = i + 1
    let rc = match params[i] {
      Text(s) => wb_sqlite_bind_text(stmt, idx, @utf8.encode(s))
      Blob(b) => wb_sqlite_bind_blob(stmt, idx, b)
      Int(n) => wb_sqlite_bind_int(stmt, idx, n)
      Int64(n) => wb_sqlite_bind_int64(stmt, idx, n)
    }
    if rc != SQLITE_OK {
      wb_sqlite_finalize(stmt)
      raise @api.FlagError::StorageUnavailable
    }
  }
  stmt
}

///|
fn col_text(stmt : SqliteStmt, col : Int32) -> String raise @api.FlagError {
  let raw = wb_sqlite_column_bytes_copy(stmt, col)
  @utf8.decode(raw) catch {
    _ => raise @api.FlagError::StorageUnavailable
  }
}
