///|
fn scoped_cap(
  scopes : Array[String],
) -> @wb.Policy[@db.FlagSqliteStore, (@db.FlagSqliteStore, @wb.Principal)] {
  @wb.Policy::authenticated(scopes~, grant=(store, principal) => {
    (store, principal)
  })
}

///|
fn check_flag_acl(
  cap : (@db.FlagSqliteStore, @wb.Principal),
  key : String,
) -> Unit raise @wb.PolicyError {
  let (store, principal) = cap
  let allowed = store.is_allowed(principal.subject, key) catch {
    _ => raise @wb.PolicyError::Forbidden("failed to check ACL for '\{key}'")
  }
  if !allowed {
    raise @wb.PolicyError::Forbidden(
      "caller '\{principal.subject}' is revoked from flag '\{key}'",
    )
  }
}

///|
pub fn flagdesk_app() -> @wb.App[@db.FlagSqliteStore] {
  let app : @wb.App[@db.FlagSqliteStore] = @wb.App::new()

  app.add(
    @wb.bind(@api.list_flags_spec(), scoped_cap(["flags:read"]), (cap, input) => {
      let (store, _) = cap
      store.list_flags(input)
    }),
  )

  app.add(
    @wb.bind(
      @api.get_flag_spec(),
      scoped_cap(["flags:read"]),
      authorize=(cap, input) => check_flag_acl(cap, input.key),
      (cap, input) => {
        let (store, _) = cap
        store.get_flag(input.key)
      },
    ),
  )

  app.add(
    @wb.bind(
      @api.create_flag_spec(),
      scoped_cap(["flags:write"]),
      authorize=(cap, input) => check_flag_acl(cap, input.key),
      (cap, input) => {
        let (store, principal) = cap
        store.create_flag(principal, input)
      },
    ),
  )

  app.add(
    @wb.bind(
      @api.update_flag_spec(),
      scoped_cap(["flags:write"]),
      authorize=(cap, input) => check_flag_acl(cap, input.key),
      (cap, input) => {
        let (store, principal) = cap
        store.update_flag(principal, input)
      },
    ),
  )

  app.add(
    @wb.bind(
      @api.delete_flag_spec(),
      scoped_cap(["flags:admin"]),
      authorize=(cap, input) => check_flag_acl(cap, input.key),
      (cap, input) => {
        let (store, principal) = cap
        store.delete_flag(principal, input.key)
      },
    ),
  )

  app
}
