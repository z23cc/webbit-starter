///|
#derive(Debug, Eq, ToJson, FromJson)
pub(all) enum FlagEnv {
  Dev
  Staging
  Prod
}

///|
pub fn flag_env_schema() -> @wb.Schema[FlagEnv] {
  @wb.enum_str(
    [("dev", Dev), ("staging", Staging), ("prod", Prod)],
    desc="Target deployment environment",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct FlagView {
  key : String
  env : FlagEnv
  enabled : Bool
  rollout_pct : Int32
  description : String
  owner : String
  revision : Int32
}

///|
pub fn flag_view_schema() -> @wb.Schema[FlagView] {
  @wb.record(
    key => {
      env => {
        enabled => {
          rollout_pct => {
            description => {
              owner => {
                revision => FlagView::{
                  key,
                  env,
                  enabled,
                  rollout_pct,
                  description,
                  owner,
                  revision,
                }
              }
            }
          }
        }
      }
    },
    b => {
      b
      .req("key", @wb.string(min_len=2, max_len=64, trim=true), v => v.key)
      .req("env", flag_env_schema(), v => v.env)
      .req("enabled", @wb.boolean(), v => v.enabled)
      .req("rollout_pct", @wb.int(min=0, max=100), v => v.rollout_pct)
      .req("description", @wb.string(min_len=1, max_len=200), v => v.description)
      .req("owner", @wb.string(min_len=1, max_len=64), v => v.owner)
      .req("revision", @wb.int(min=1), v => v.revision)
    },
    desc="Feature flag state and optimistic-lock revision",
  )
}

///|
#derive(Debug, Eq)
pub(all) struct ListFlagsInput {
  env : FlagEnv?
  enabled : Bool?
}

///|
pub fn list_flags_input_schema() -> @wb.Schema[ListFlagsInput] {
  @wb.record(env => enabled => ListFlagsInput::{ env, enabled, }, b => {
    b
    .opt("env", flag_env_schema(), v => v.env)
    .opt("enabled", @wb.boolean(), v => v.enabled)
  })
}

///|
#derive(Debug, Eq)
pub(all) struct ListFlagsOutput {
  items : Array[FlagView]
}

///|
pub fn list_flags_output_schema() -> @wb.Schema[ListFlagsOutput] {
  @wb.record(items => ListFlagsOutput::{ items, }, b => {
    b.req("items", @wb.array(flag_view_schema()), v => v.items)
  })
}

///|
#derive(Debug, Eq)
pub(all) struct FlagKeyInput {
  key : String
}

///|
pub fn flag_key_input_schema() -> @wb.Schema[FlagKeyInput] {
  @wb.record(key => FlagKeyInput::{ key, }, b => {
    b.req("key", @wb.string(min_len=2, max_len=64, trim=true), v => v.key)
  })
}

///|
#derive(Debug, Eq)
pub(all) struct CreateFlagInput {
  key : String
  env : FlagEnv
  enabled : Bool
  rollout_pct : Int32
  description : String
  owner : String
}

///|
pub fn create_flag_input_schema() -> @wb.Schema[CreateFlagInput] {
  @wb.record(
    key => {
      env => {
        enabled => {
          rollout_pct => {
            description => {
              owner => CreateFlagInput::{
                key,
                env,
                enabled,
                rollout_pct,
                description,
                owner,
              }
            }
          }
        }
      }
    },
    b => {
      b
      .req("key", @wb.string(min_len=2, max_len=64, trim=true), v => v.key)
      .req("env", flag_env_schema(), v => v.env)
      .req("enabled", @wb.boolean(), v => v.enabled)
      .req("rollout_pct", @wb.int(min=0, max=100), v => v.rollout_pct)
      .req("description", @wb.string(min_len=1, max_len=200), v => v.description)
      .req("owner", @wb.string(min_len=1, max_len=64), v => v.owner)
    },
  )
}

///|
#derive(Debug, Eq)
pub(all) struct UpdateFlagInput {
  key : String
  enabled : Bool
  rollout_pct : Int32
  description : String?
  expected_revision : Int32?
  change_ticket : String?
}

///|
pub fn update_flag_input_schema() -> @wb.Schema[UpdateFlagInput] {
  @wb.record(
    key => {
      enabled => {
        rollout_pct => {
          description => {
            expected_revision => {
              change_ticket => UpdateFlagInput::{
                key,
                enabled,
                rollout_pct,
                description,
                expected_revision,
                change_ticket,
              }
            }
          }
        }
      }
    },
    b => {
      b
      .req("key", @wb.string(min_len=2, max_len=64, trim=true), v => v.key)
      .req("enabled", @wb.boolean(), v => v.enabled)
      .req("rollout_pct", @wb.int(min=0, max=100), v => v.rollout_pct)
      .opt("description", @wb.string(min_len=1, max_len=200), v => v.description)
      .opt("expected_revision", @wb.int(min=1), v => v.expected_revision)
      .opt("change_ticket", @wb.string(min_len=3, max_len=64, trim=true), v => {
        v.change_ticket
      })
    },
  )
}

///|
#derive(Debug, Eq)
pub(all) struct DeleteFlagOutput {
  deleted_key : String
  final_revision : Int32
}

///|
pub fn delete_flag_output_schema() -> @wb.Schema[DeleteFlagOutput] {
  @wb.record(
    deleted_key => {
      final_revision => DeleteFlagOutput::{ deleted_key, final_revision, }
    },
    b => {
      b
      .req("deleted_key", @wb.string(min_len=2), v => v.deleted_key)
      .req("final_revision", @wb.int(min=1), v => v.final_revision)
    },
  )
}

///|
#derive(Debug, Eq)
pub(all) suberror FlagError {
  NotFound(key~ : String)
  AlreadyExists(key~ : String)
  RevisionConflict(key~ : String, expected~ : Int32, actual~ : Int32)
  ProdTicketRequired(key~ : String)
  StorageUnavailable
}

///|
pub impl @wb.IntoFault for FlagError with fn fault(self) {
  match self {
    NotFound(key~) =>
      @wb.Fault::not_found(
        code="flag.not_found",
        message="Feature flag '\{key}' does not exist.",
        pointer="/key",
        hint="Inspect available flag keys with flags_list.",
        suggested_ops=["flags_list"],
      )
    AlreadyExists(key~) =>
      @wb.Fault::conflict(
        code="flag.already_exists",
        message="Feature flag '\{key}' already exists.",
        pointer="/key",
        hint="Inspect the existing flag via flags_get or choose another key.",
        suggested_ops=["flags_get", "flags_list"],
      )
    RevisionConflict(key~, expected~, actual~) =>
      @wb.Fault::conflict(
        code="flag.revision_conflict",
        message="Feature flag '\{key}' is at revision \{actual}, not \{expected}.",
        pointer="/expected_revision",
        hint="Call flags_get to review the latest state, then retry with the new expected_revision and a fresh idempotency key.",
        suggested_ops=["flags_get"],
      )
    ProdTicketRequired(key~) =>
      @wb.Fault::validation(
        [
          {
            pointer: "/change_ticket",
            code: "flag.prod_ticket_required",
            message: "Enabling prod flag '\{key}' at 100% rollout requires a change_ticket.",
          },
        ],
        code="flag.prod_ticket_required",
        message="Enabling prod flag '\{key}' at 100% rollout requires a change_ticket.",
        hint="Inspect the flag via flags_get and supply a non-empty change_ticket (for example CHG-2026).",
        suggested_ops=["flags_get"],
      )
    StorageUnavailable =>
      @wb.Fault::transient(
        code="flag.storage_unavailable",
        message="SQLite storage is temporarily unavailable.",
        hint="Retry with the same idempotency key and unchanged arguments.",
      )
  }
}

///|
fn sample_flag() -> FlagView {
  {
    key: "checkout_v2",
    env: Prod,
    enabled: true,
    rollout_pct: 25,
    description: "New checkout flow",
    owner: "payments-team",
    revision: 1,
  }
}

///|
pub fn list_flags_spec() -> @wb.OpSpec[
  ListFlagsInput,
  ListFlagsOutput,
  FlagError,
] {
  @wb.OpSpec::new(
    name="flags_list",
    toolset="flags",
    summary="List feature flags with optional environment and enabled filters",
    effect=ReadOnly,
    idempotent=true,
    input=list_flags_input_schema(),
    output=list_flags_output_schema(),
    http=@wb.HttpBind::new(Get, "/flags"),
    mcp=@wb.McpBind::default(title="List feature flags"),
    input_samples=[{ env: Some(Prod), enabled: Some(true), }],
    output_samples=[{ items: [sample_flag()], }],
    error_samples=[StorageUnavailable],
  )
}

///|
pub fn get_flag_spec() -> @wb.OpSpec[FlagKeyInput, FlagView, FlagError] {
  @wb.OpSpec::new(
    name="flags_get",
    toolset="flags",
    summary="Get a single feature flag and its current revision by key",
    effect=ReadOnly,
    idempotent=true,
    input=flag_key_input_schema(),
    output=flag_view_schema(),
    http=@wb.HttpBind::new(Get, "/flags/{key}"),
    mcp=@wb.McpBind::default(title="Get feature flag"),
    input_samples=[{ key: "checkout_v2", }],
    output_samples=[sample_flag()],
    error_samples=[NotFound(key="missing_flag"), StorageUnavailable],
  )
}

///|
pub fn create_flag_spec() -> @wb.OpSpec[CreateFlagInput, FlagView, FlagError] {
  @wb.OpSpec::new(
    name="flags_create",
    toolset="flags",
    summary="Create a new feature flag (requires an idempotency key)",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input=create_flag_input_schema(),
    output=flag_view_schema(),
    http=@wb.HttpBind::new(Post, "/flags", success_status=201),
    mcp=@wb.McpBind::default(title="Create feature flag"),
    input_samples=[
      {
        key: "smart_search",
        env: Staging,
        enabled: true,
        rollout_pct: 50,
        description: "Semantic search ranking",
        owner: "search-team",
      },
    ],
    output_samples=[
      {
        key: "smart_search",
        env: Staging,
        enabled: true,
        rollout_pct: 50,
        description: "Semantic search ranking",
        owner: "search-team",
        revision: 1,
      },
    ],
    error_samples=[AlreadyExists(key="checkout_v2"), StorageUnavailable],
    reconcile_ops=["flags_get", "flags_list"],
  )
}

///|
pub fn update_flag_spec() -> @wb.OpSpec[UpdateFlagInput, FlagView, FlagError] {
  @wb.OpSpec::new(
    name="flags_update",
    toolset="flags",
    summary="Update a feature flag with optimistic locking and prod 100% ticket guard",
    effect=Mutating,
    idempotent=false,
    replay=Required,
    input=update_flag_input_schema(),
    output=flag_view_schema(),
    http=@wb.HttpBind::new(Patch, "/flags/{key}"),
    mcp=@wb.McpBind::default(title="Update feature flag"),
    input_samples=[
      {
        key: "checkout_v2",
        enabled: true,
        rollout_pct: 100,
        description: Some("Full production rollout"),
        expected_revision: Some(1),
        change_ticket: Some("CHG-2026"),
      },
    ],
    output_samples=[
      {
        key: "checkout_v2",
        env: Prod,
        enabled: true,
        rollout_pct: 100,
        description: "Full production rollout",
        owner: "payments-team",
        revision: 2,
      },
    ],
    error_samples=[
      NotFound(key="missing_flag"),
      RevisionConflict(key="checkout_v2", expected=1, actual=2),
      ProdTicketRequired(key="checkout_v2"),
      StorageUnavailable,
    ],
    reconcile_ops=["flags_get"],
  )
}

///|
pub fn delete_flag_spec() -> @wb.OpSpec[
  FlagKeyInput,
  DeleteFlagOutput,
  FlagError,
] {
  @wb.OpSpec::new(
    name="flags_delete",
    toolset="flags_admin",
    summary="Delete a feature flag (admin scope required)",
    effect=Destructive,
    idempotent=false,
    replay=Required,
    input=flag_key_input_schema(),
    output=delete_flag_output_schema(),
    http=@wb.HttpBind::new(Delete, "/flags/{key}"),
    mcp=@wb.McpBind::default(title="Delete feature flag"),
    input_samples=[{ key: "legacy_banner", }],
    output_samples=[{ deleted_key: "legacy_banner", final_revision: 3, }],
    error_samples=[NotFound(key="missing_flag"), StorageUnavailable],
    reconcile_ops=["flags_get", "flags_list"],
  )
}
