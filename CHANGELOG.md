# Data Engineers Snowflake DataOps Utils Project Changelog
This file contains the changelog for the Data Engineers Snowflake DataOps Utils project, detailing updates, fixes, and enhancements made to the project over time.

## v2.0.1 - 2026-12-09 - Fix NUMBER default-precision false mismatch in clean_functions

### Fixed
- Fixed `extract_param_type` (used by `has_matching_nodes`/`clean_functions`) never matching a parameter explicitly declared with NUMBER/DECIMAL/NUMERIC's default precision and scale, `(38, 0)` - Snowflake elides that specific default from `information_schema.{functions,procedures}.argument_signature`, reporting bare `NUMBER` back instead of `NUMBER(38,0)`. A dbt `stored_procedure`/UDF model whose `meta.parameters` wrote out `NUMBER(38,0)` explicitly (e.g. copied from a `DESCRIBE`/`GET_DDL` output) therefore never matched the live signature on either the literal or types-only comparison, so `clean_functions` treated the object as orphaned and dropped it on `on-run-end` on *every single run* - immediately after that same run had just (re)created it, since the hook runs after the build step. Confirmed live: a procedure repeatedly created then dropped ~15-30 seconds later across many consecutive days of runs, left missing after whichever run happened to not rebuild it.
- Added `normalize_param_type` helper (`macros/clean/_helpers.sql`) which collapses `number(38,0)`/`decimal(38,0)`/`numeric(38,0)` (with or without a space after the comma) to bare `number`; `extract_param_type` now runs its result through it before returning, so both call sites (`clean_functions`, `has_matching_nodes`) get the normalization automatically. A genuinely different precision (e.g. `NUMBER(15, 2)`) is left untouched.
- Added regression coverage in `integration_tests/macros/test_has_matching_nodes.sql` (tests 23-25) for the default-precision match, the full-signature-with-names variant, and the negative case confirming a non-default precision is still compared exactly.

## v2.0.0 - 2026-11-25 - package move to dbt_monitorial_snowflake_cortex

### Added
- Added `integration_tests/macros/test_is_docs_generate_invocation.sql`: a pure-logic `run-operation` test covering `is_docs_generate_invocation` against dbt-core and dbt Fusion invocation patterns, including the adversarial `--vars`/`--select` false-positive cases below.

### Changed
- Removed `add_snowflake_intelligence_agent(si_name, agents)` and `remove_snowflake_intelligence_agent(si_name, agents)` macros from this package and moved them into the dbt package `dbt_monitorial_snowflake_cortex`. This is a breaking change for consumers of those macros.

### Fixed
- Fixed macros `depends_on_ref` and `depends_on_source` for dbt 2.x (Fusion) compatibility when generating docs: under dbt Fusion, `flags.WHICH` reports `compile` for both `dbt compile` and `dbt docs generate`, so `flags.WHICH` alone can't distinguish them. Both macros now delegate to a new internal helper macro, `is_docs_generate_invocation(which, invocation_command)` (`macros/dependancies/is_docs_generate_invocation.sql`), which checks whether the leading run of non-flag tokens in `invocation_args_dict.invocation_command` ends in `docs generate` -- not anchored to a specific `dbt`/`dbt.exe` executable name (which can't be assumed stable across the CLI, `snow dbt execute`, or a managed execution environment like dbt Projects on Snowflake), and not a substring search across the whole command line, which could false-positive on something like `--vars '{"note":"docs generate"}'`. The `run` branch explicitly excludes docs-generation to avoid firing both directions of the dependency edge at once.

## v1.6.0 - 2026-11-23 - apply_database_roles grant_objects, snowflake_intelligence agent attach/detach

### Added
- Added a `grant_objects` key to `apply_database_roles(database_roles)`'s per-role payload (`macros/grants/apply_database_roles.sql`): an optional list of `{object_type, objects, grant_types}` dicts, run after `inherited` grants, delegating to `grant_database_role_object`. Lets a payload grant a database role direct access to a specific object -- in particular, object types Snowflake doesn't support `INHERITED` grants for at all (e.g. `AGENT`), where `inherited` was never an option. Mirrors the existing `revoke_objects` key's shape and is additive/backward-compatible: omitting `grant_objects` entirely is a no-op.
- Added `add_snowflake_intelligence_agent(si_name, agents)` and `remove_snowflake_intelligence_agent(si_name, agents)` macros (new `macros/snowflake_intelligence/` directory): attach/detach one or more Cortex Agents to/from a Snowflake Intelligence (CoWork) object via `ALTER SNOWFLAKE INTELLIGENCE <si_name> ADD|DROP AGENT <db>.<schema>.<agent>`. Unlike `GRANT`/`REVOKE`, this `ALTER` is **not idempotent** in Snowflake (re-adding an already-attached agent, or dropping one that isn't attached, raises an error -- confirmed live), so both macros check `SHOW AGENTS IN SNOWFLAKE INTELLIGENCE <si_name>` first and only issue a statement for agents whose attachment state actually needs to change. Duplicate entries within the same `agents` list (including case-variant duplicates) are deduplicated rather than queued twice, since the first statement would change the account's actual attachment state before a duplicate second statement runs and hits the same error. `agents` entries are `'SCHEMA.AGENT_NAME'` strings resolved against the current `target.database` (never hardcoded), matching this package's existing `grant_database_role_object`-style convention.

## v1.5.0 - 2026-11-20 - apply_database_roles, database-role revokes

### Added
- Added `apply_database_roles(database_roles)` macro (`macros/grants/apply_database_roles.sql`): a declarative orchestrator that takes a single dict keyed by database role name -- each value configuring a `comment`, `inherited` (current + future) privilege grants, `include_schemas`/`exclude_schemas` scoping, per-target `roles` (account roles) / `applications` mappings, and optional explicit `revoke_inherited`/`revoke_objects` lists -- and drives `create_database_role`, `revoke_database_role_inherited_privileges`, `revoke_database_role_object`, `grant_database_role_inherited_privileges`, `grant_database_role_to_role`, and `grant_database_role_to_application` on the caller's behalf. Lets a consuming project collapse a hand-rolled multi-step database-role setup block into a single macro call against one payload.
  - `revoke_inherited`/`revoke_objects` are explicit-only, not automatic reconciliation: Snowflake has no reliable way to pre-check a database role's existing inherited grants on all account versions (no `SHOW INHERITED GRANTS` / no `IS_INHERITED` column on `SHOW GRANTS TO DATABASE ROLE` everywhere), so nothing not declared in the payload is ever auto-revoked. Revokes run before grants for each role.
  - Each `revoke_inherited` entry's `include_schemas`/`exclude_schemas` is fully independent of the role's own top-level scope -- omitting both on an entry scopes that revoke to the whole database. This is deliberate: the main use case is cleaning up a role's *previous*, typically broader, scope while narrowing it going forward, which needs the revoke to target the *old* scope, not the role's new, narrower `include_schemas`.
  - Inherited grants have no object-level exceptions (a genuine Snowflake limitation): a `revoke_objects` entry cannot remove access already granted via an overlapping `inherited`/`GRANT INHERITED` entry for the same object and privilege, regardless of statement order. `revoke_objects` only removes a *direct* (non-inherited) grant.
- Added `revoke_database_role_object(object_type, objects, grant_types, database_roles)` macro (`macros/grants/revoke_database_role_object.sql`), mirroring `grant_database_role_object`'s signature and object-identifier conventions (including `schema.name(arg_types)` for procedures/functions) but issuing `REVOKE` instead of `GRANT`. Fills the gap where a database role needs to lose a specific object-level privilege (e.g. `SELECT` on a table) -- previously only possible by hand-writing the `REVOKE` statement, since the existing `grant_database_role_*` macros are grant-only.
- Added `revoke_database_role_inherited_privileges(object_type, permissions, database_roles, include_schemas, exclude_schemas)` macro (`macros/grants/revoke_database_role_inherited_privileges.sql`), mirroring `grant_database_role_inherited_privileges`'s three scoping modes: an explicit `include_schemas` list, an `exclude_schemas` list (resolved against all schemas in the database), or neither (whole database). `SCHEMA`-type privileges are a special case only when `include_schemas`/`exclude_schemas` resolves to a named schema list -- a schema can't contain other schemas, so they're revoked directly on each named schema instead of via `REVOKE INHERITED`; for true whole-database scope (no filters), `SCHEMA` uses the same single `IN DATABASE` `REVOKE INHERITED` statement as any other type (`SCHEMA` is a valid `INHERITED` target when the container is `DATABASE`), since only a matching-scope `REVOKE INHERITED` actually removes a pre-existing `GRANT INHERITED` and covers schemas created since that grant was made. An explicitly empty `include_schemas`/resolved `exclude_schemas` list correctly produces zero statements rather than falling back to a broader scope. `grant_database_role_inherited_privileges` was updated to match this same `SCHEMA` routing on the grant side. Used by `apply_database_roles`'s `revoke_inherited` payload key, and also usable standalone.
- Added `integration_tests/macros/test_database_role_macros.sql` (`dbt run-operation test_database_role_macros`), live-verifying `create_database_role`, `grant_database_role_schema_privileges`, `grant_database_role_object`/`revoke_database_role_object`, `grant_database_role_to_role`, and `apply_database_roles` (full payload: create + `inherited`/`revoke_inherited` scoped via `include_schemas` + `revoke_objects` + `roles` mapping, proving the revoke paths actually remove a previously-granted privilege) against a live Snowflake connection, with cleanup of the scratch database roles it creates. Role names are suffixed with `target.schema` and uppercased, since database roles are database-scoped (shared across the `dbt-core`/`dbt-fusion` CI matrix legs) and Snowflake normalizes unquoted identifiers to uppercase. Deliberately does NOT exercise the `GRANT`/`REVOKE INHERITED` keyword itself (for whole-database `SCHEMA` or any non-`SCHEMA` type) or `grant_database_role_to_application` live: `INHERITED` is not available on every Snowflake account/edition (confirmed live: `Unsupported feature 'INHERITED'`), and `run_query()` failures can't be caught in Jinja/dbt macros (no try/except), so a live `INHERITED` call would risk breaking this test on any account without the feature enabled; granting to an application needs a real installed Native App. Added to the CI integration test step in `.github/workflows/integration_tests.yml`. The role used by the `apply_database_roles` test (Test 6) is seeded via a creation-only `apply_database_roles` call (not a direct `create_database_role` call), so the test's "did `apply_database_roles` create the role" assertion actually exercises the orchestrator's own creation step rather than trivially passing against a role that already existed from a separate setup call.
- Added a workflow-level `concurrency` group to `.github/workflows/integration_tests.yml` (`integration-tests-shared-snowflake-db`, `queue: max`). Every run of this workflow -- across any branch or PR -- shares the same `SNOWFLAKE_DATABASE` and fixed per-engine schema (`DBT_CI_TESTS`/`DBT_CI_TESTS_FUSION`), so two overlapping runs could race on the same scratch database role (one run's teardown dropping a role the other run is still granting/checking). `queue: max` lets overlapping runs wait in order instead of GitHub's default `queue: single` behavior, where a new run would cancel any existing *pending* run outright (leaving that run's PR without a completed check) rather than queuing behind it.

## v1.4.1 - 2026-11-19 - grant_database_role_to_application

### Added
- Added `grant_database_role_to_application` macro (`macros/grants/grant_database_role_to_application.sql`), mirroring the existing `grant_database_role_to_role` pattern: grants a database role directly to one or more Snowflake Native Apps via `GRANT DATABASE ROLE <db>.<role> TO APPLICATION <app>;`. Statements are executed unconditionally since `GRANT DATABASE ROLE` is idempotent (Snowflake has no reliable `SHOW GRANTS OF DATABASE ROLE` to pre-check existing state).

## v1.4.0 - 2026-11-08 - apply_data_metric_functions

### Added
- Added `apply_data_metric_functions` macro (new `macros/data_metric_functions/` directory): a post-hook that attaches Snowflake Data Metric Functions (DMFs) to a model, re-applied on every run since `CREATE OR REPLACE TABLE|VIEW` drops any previously attached DMF bindings from scratch. Ported from a consuming project where it had already been running in production, and generalized for reuse across projects.
  - **System DMFs** via per-column `config.meta` keys: `dmf_not_null` -> `SNOWFLAKE.CORE.NULL_COUNT`, `dmf_unique` -> `SNOWFLAKE.CORE.DUPLICATE_COUNT` (intended only for genuinely-unique columns, e.g. a `merge`-style model's primary key), `dmf_accepted_values` -> `SNOWFLAKE.CORE.ACCEPTED_VALUES` (a list of strings and/or numbers).
  - **Custom DMFs** (authored via `dbt_dataengineers_materializations`' `data_metric_function` materialization) via a model-level `config.meta.dmf_custom` list of `{ref, columns, expectation_name, expectation_value}` entries. The custom DMF's relation is resolved via `builtins.ref(entry.ref)` -- dbt's unmodified `ref()`, bypassing any project-level `ref()` override -- rather than assumed, so renames/relocations are picked up automatically. This resolution happens unconditionally (not only when `execute` is true) so dbt's parser records the DAG dependency, guaranteeing the custom DMF exists before the target model's post-hook tries to attach it.
  - `DATA_METRIC_SCHEDULE` is set on the object once per run, resolved in order: the model's own `config.meta.dmf_schedule`, then the new `dmf_schedule` var, then `'60 MINUTE'` as the final hardcoded fallback.
  - Only `table`, `view`, and `materialized_view` are supported -- all three are fully recreated (`CREATE OR REPLACE`) on every run, which is what makes unconditionally re-ADDing every configured DMF on every run safe. Calling the macro on an unsupported materialization (e.g. `incremental`, `snapshot`, both of which persist the same object across runs and would reject a repeat `ADD` of an already-attached binding) raises a clear compiler error instead of guessing and failing later with an obscure Snowflake error.

### Fixed
- Fixed a SQL-quoting bug in `dmf_accepted_values` rendering: string enum values were previously rendered unquoted (`map('string') | join(', ')`), so a column with string accepted values (e.g. `['open', 'closed']`) produced an invalid `IN (open, closed)` clause (parsed as bare identifiers, not string literals) and made the post-hook fail outright. String values are now rendered as single-quoted SQL literals, with backslashes escaped before embedded single quotes (so a literal `\` in a value isn't misread as the start of an escape sequence by Snowflake's string literal parser); numeric values remain unquoted.
- Fixed the custom-DMF `ref()` call being inside the `execute` guard, so dbt's parser never recorded the DAG dependency on the custom DMF model -- the target model's post-hook could run before the custom DMF existed. The ref is now resolved unconditionally, outside any `execute` check.
- Fixed `materialized_view` always using `ALTER VIEW` for the `DATA_METRIC_SCHEDULE` statement; Snowflake requires `ALTER MATERIALIZED VIEW` for that specific statement, but `ALTER VIEW` (not `ALTER MATERIALIZED VIEW`) for the actual `ADD DATA METRIC FUNCTION` statements. The macro now resolves these two ALTER keywords separately per materialization.
- Fixed unmapped/unsupported materializations (e.g. `incremental`, `snapshot`, `dynamic_table`) silently defaulting to `view` and failing later with an obscure Snowflake error; the macro now raises a clear compiler error up front for anything outside the supported `table`/`view`/`materialized_view` set.
- Fixed identifiers being blindly uppercased instead of respecting dbt's actual quoting: the target relation now uses `this` (dbt's own correctly-quoted reference to the current model) instead of a manually reconstructed, force-uppercased `database.schema.identifier` string, and each column is rendered via `adapter.quote(column)` only when that column's `quote: true` is set, otherwise as the plain column name (an unquoted identifier resolves case-insensitively in Snowflake regardless). `dmf_custom` column names are the one exception -- they're taken from `meta` as given, since there's no per-column quote metadata available for a name supplied through a custom DMF's `columns` list.
- Removed a README usage example bug: Python-style `#` comments inside the `config()` Jinja expression are not valid Jinja syntax and would fail to parse if copied verbatim into a model.
- Fixed empty `dmf_accepted_values` lists and empty/missing `dmf_custom[].columns` rendering invalid SQL (`IN ()`, `ON ()`) that only failed once the post-hook actually ran against Snowflake; both are now caught with a clear compiler error up front, naming the model and the invalid key.
- Fixed generated `EXPECTATION` names (built from the model alias and column name) and user-supplied `dmf_custom[].expectation_name` values not being quoted, so a column or expectation name containing a space or other character invalid in an unquoted Snowflake identifier (e.g. a column literally named `Order Status`) made the post-hook fail. All expectation names are now wrapped in `adapter.quote(...)`.

### Notes
- Each DMF attachment is a separate Snowflake DDL statement; if a later statement in the same post-hook fails, earlier statements in that run (the schedule, or earlier DMF attachments) are not rolled back. This is an inherent property of Snowflake DDL (not transactional across statements), not something this macro attempts to reconcile.
- On dbt-core (not dbt-fusion), a model using `meta.dmf_custom` must add a `-- depends_on: {{ ref(...) }}` hint as the first line of its .sql file for each referenced custom DMF. dbt-core's static dependency inference only scans the model's own .sql text for literal `ref()` calls and can't trace one that lives inside a macro invoked indirectly via `post_hook`; without the hint, dbt-core raises "dbt was unable to infer all dependencies" at compile time.
- Config values (`dmf_schedule`, `dmf_custom` entries, column/expectation names) are interpolated into the generated DDL as authored in the consuming project's own `dbt_project.yml`/model YAML, the same trust model every other macro in this package uses for config-driven DDL (e.g. `apply_meta_as_tags`, the grant macros). This is not treated as an external-input injection surface -- whoever can edit that project's config already has write access to the project and its Snowflake credentials.
- Concurrent `dbt build`/`dbt run` invocations rebuilding the same model can interleave their post-hook DDL (one run's `CREATE OR REPLACE` can occur after another run's DMF attachment, dropping it; interleaved `ADD` statements can also collide). This is an inherent limitation of running concurrent builds against the same object in Snowflake, not something this macro coordinates or locks against.
- Integration tests verify `DATA_METRIC_SCHEDULE` was set to a non-null value on both fixtures (`assert_dmf_schedule_set_correctly`), but not the exact value per fallback tier: Snowflake does not echo the literal `'<n> MINUTE'` string back verbatim in `DATA_METRIC_FUNCTION_REFERENCES.schedule`, and the exact canonical format it normalizes to could not be determined without live query access to the account this package's CI runs against. A tier-exact version of this assertion is a worthwhile follow-up once that format is known.

## v1.3.1 - 2026-10-25 - Suspended-State Check for enable_dependent_tasks

### Fixed
- Fixed `enable_dependent_tasks`: the macro now checks the current task state before calling `SYSTEM$TASK_DEPENDENTS_ENABLE`, and only calls it when the task is `SUSPENDED`. Previously, during partial dbt runs (where the root task node was not recreated/altered and was therefore already `STARTED`), the macro would call `SYSTEM$TASK_DEPENDENTS_ENABLE` unconditionally and Snowflake would raise an error. Tasks that are not suspended are now skipped with an info-level log message instead of failing the run.
- Fixed the state check to use `SHOW TASKS LIKE` instead of the invalid `SHOW TASKS ILIKE` (`SHOW TASKS` does not accept `ILIKE`; `LIKE` is already case-insensitive for this command), and to filter the result to the exact (case-insensitive) task name instead of trusting the first row returned. Without this, a `LIKE` wildcard match (e.g. `_` matching any single character) against another task in the same schema could read the wrong task's state, causing the macro to skip a suspended root or fail against a non-suspended one.
- The macro now raises a compiler error if the root task cannot be found via `SHOW TASKS`, instead of silently logging a skip, so a missing/misnamed task is surfaced instead of leaving its dependents disabled.

### Notes
- The state check and the `SYSTEM$TASK_DEPENDENTS_ENABLE` call are still two separate statements (check-then-act), as before; a task enabled by a concurrent process in the brief window between the two can still cause the dbt run to fail. This is a known, narrow limitation and is not addressed by this release.

## v1.3.0 - 2026-10-02 - Optional Current-Project Scoping for Clean Macros

### Added
- Added an opt-in `current_project_only` argument (default `False`) to `clean_models`, `clean_data_metric_functions`, `clean_generic`, `clean_functions`, `clean_schemas`, and the `clean_objects` orchestrator (which threads it through to every sub-macro it calls). When `True`, only nodes defined in the current (root) dbt project protect a deployed Snowflake object from cleanup; a model/function/etc. that exists in the database solely because an *installed package* (dependency) materializes a node with that name is treated as orphaned and becomes eligible for drop, the same as any other unmanaged object.
- Added shared helper `_clean_scope_nodes_to_current_project(nodes, current_project_only=False)` in `macros/clean/_helpers.sql` to keep the filtering logic in one place across all six macros.

### Notes
- Default (`current_project_only=False`) preserves prior behavior exactly: nodes from installed packages still protect matching objects from cleanup. This is a backward-compatible, opt-in change -- no existing `clean_*` invocation needs to be updated.
- `sources` are intentionally left unfiltered in `clean_models` and `clean_schemas` regardless of `current_project_only`, since sources represent pre-existing/externally-managed tables that dbt does not create, so they should protect a matching object regardless of which package declares the source.
- `clean_stale_models` (time-based cleanup, does not reference `graph.nodes`) and `has_matching_nodes` (a generic matcher that already operates on whatever `nodes` list its caller passes in) were not changed.
- `project_name` is a built-in dbt Jinja context global that resolves to the name of the consuming/root project (from its `dbt_project.yml`), not the package's own name -- confirmed via live `dbt run-operation` testing.

## v1.2.0 - 2026-09-17 - Database Role Grant Macros

### Added
- Added `create_database_role` macro to create one or more Snowflake database roles (`CREATE DATABASE ROLE IF NOT EXISTS`). Idempotent by design -- deliberately avoids `CREATE OR REPLACE`, since Snowflake docs warn that recreating a database role drops it from any shares it has been granted to.
- Added `grant_database_role_schema_privileges` macro to grant schema-level privileges (e.g. `USAGE`, `MONITOR`, `CREATE TABLE`) on one or more schemas to one or more database roles.
- Added `grant_database_role_object_privileges` macro to bulk-grant privileges on ALL objects of a specific type within one or more schemas to one or more database roles (`GRANT ... ON ALL <TYPE>S IN SCHEMA ... TO DATABASE ROLE ...`).
- Added `grant_database_role_object` macro to grant privileges on specific named objects to one or more database roles, mirroring the existing `grant_object` macro's grant-only, skip-if-already-granted behaviour but for `TO DATABASE ROLE` instead of `TO ROLE`.
- Added `grant_database_role_to_role` macro to grant a database role to one or more account roles (`GRANT DATABASE ROLE ... TO ROLE ...`), establishing a role hierarchy.
- Added `grant_database_role_inherited_privileges` macro to grant Snowflake `INHERITED` privileges (`GRANT INHERITED ... ON ALL <TYPE>S IN {DATABASE|SCHEMA} ... TO DATABASE ROLE ...`) so a privilege automatically applies to every current and future object of a type in scope. Supports an explicit schema `include_schemas` list, an `exclude_schemas` list resolved against all schemas in the database, or neither (whole-database scope via a single `IN DATABASE` statement).
- Added `grant_database_role_object_by_prefix` macro to grant privileges to database roles on all objects of a type whose name starts with a given prefix, within one or more schemas (`include_schemas`) or across the whole database (`exclude_schemas` or neither). Discovers matching object names via `SHOW <TYPE>S LIKE '<prefix>%' IN SCHEMA ...` and delegates the actual grant to `grant_database_role_object`.

### Fixed
- Fixed `create_database_role`: the `comment` argument was interpolated into the generated SQL without escaping single quotes, so a comment containing an apostrophe (e.g. `O'Reilly`) produced invalid SQL. Single quotes in `comment` are now escaped (`''`) before interpolation.
- Fixed `grant_database_role_object_privileges`: object type pluralization blindly appended `S`, producing invalid Snowflake syntax for types whose plural isn't formed that way (e.g. `MASKING POLICY` became `MASKING POLICYS` instead of `MASKING POLICIES`). Added a shared `_grants_pluralize_object_type` helper that correctly pluralizes types ending in a consonant + `Y`, and reused it in `grant_database_role_inherited_privileges` and `grant_database_role_object_by_prefix`.
- Fixed `grant_database_role_object`: the idempotency check compared Snowflake's uppercase `SHOW GRANTS` privilege values against the caller-supplied `grant_types` without normalizing case, so lowercase input (e.g. `['select']`) failed to match an existing `SELECT` grant and caused a duplicate `GRANT` statement to be issued. `grant_types` is now normalized to uppercase before comparison.

### Notes
- `information_schema.object_privileges` (used by existing bulk coverage-checking helpers such as `_grants_get_schema_full_coverage`) does not reliably surface `DATABASE_ROLE` grantees -- Snowflake's documented `GRANTED_TO` values for that view are `ROLE`, `APPLICATION`, and `APPLICATION ROLE` only. `grant_database_role_schema_privileges`, `grant_database_role_object_privileges`, and `grant_database_role_inherited_privileges` therefore execute their `GRANT` statements unconditionally rather than attempting an unreliable pre-check; this is safe because Snowflake `GRANT` and `GRANT INHERITED` statements are inherently idempotent (re-granting an already-held privilege is a no-op). `grant_database_role_object` instead checks existing state via `SHOW GRANTS ON <object>` filtered to `granted_to = 'DATABASE_ROLE'`, which does correctly report database role grantees; `grant_database_role_object_by_prefix` reuses this same check by delegating to `grant_database_role_object` after resolving matching object names.
- `GRANT INHERITED` requires the `FEATURE_RBAC_INHERITED_GRANTS` account parameter to be enabled, and is subject to Snowflake's documented limitations: `OWNERSHIP`, account-only privileges, and `USAGE` on `ROLE`/`USER`/`STREAMLIT`/`XMLA_ENDPOINT` cannot be granted as inherited privileges; `ORGANIZATION`, `APPLICATION`, `APPLICATION PACKAGE`, `SHARE`, and `INTEGRATION` cannot be targets of an inherited grant. For executable object types (e.g. `FUNCTION`, `PROCEDURE`, `TASK`), an inherited `USAGE`/`EXECUTE` grant lets the role invoke every current and future owner's-rights object in scope -- review scope carefully for these types.
- Verified all seven macros live against Snowflake (create role, grant schema/object/inherited/prefix-matched privileges, grant to a role, verify via `SHOW GRANTS` / `SHOW INHERITED GRANTS`, then drop the role) on both dbt-core (1.11.12) and dbt Fusion (2.0.4), including confirming `grant_database_role_object`'s idempotency check correctly skips a privilege already held via a bulk grant.

## v1.1.0 - 2026-09-16 - dbt Fusion (dbt 2.0) Macro Compatibility Hardening

### Fixed
- Fixed `get_default_merge_statement` macro to call the public, adapter-dispatched `get_merge_sql()` macro instead of the internal `default__get_merge_sql()` macro. Calling a `default__`-prefixed macro directly bypasses dispatch and is not guaranteed to exist under dbt Fusion's macro resolution.
- Fixed several `clean_*`, `database_clone*`, and `drop_views_in_schema_for_snapshots` macros that read `run_query()` results using Agate-specific positional access (`result.values()[N]`, `.columns[N].values()`). Replaced with named-column dict access (`result['COLUMN_NAME']`). Also fixes a latent bug in `clean_generic` where a hardcoded `schema_index` (3, or 4 for `TASK`, 2 for `SECRET`) was used to locate the schema column positionally in `SHOW <OBJECT>S` output instead of by name.
- Fixed `clean_generic`, `clean_data_metric_functions`, `enable_dependent_tasks`, and `execute_task` macros: replaced `selectattr("config.materialized", "equalto", ...)` (a dotted-path filter that Jinja's `selectattr` does not natively support and only worked by accident of Python attribute resolution) with an explicit loop checking `node.config.get("materialized")`.
- Fixed `apply_meta_as_tags` macro: `materialization_map[model.config.get("materialized")]` could raise `KeyError` for an unmapped materialization; changed to `.get()` with a fallback to the raw materialization value.
- Fixed `unknown_member` macro: added the missing `if graph.nodes else []` guard around `graph.nodes.values()` iteration, consistent with the other `clean_*` macros.
- Removed unused, broken helper macros `_ownership_run` and `_ownership_build` from `macros/grants/_helpers.sql`. `_ownership_build` used `call(attribute(dbt_dataengineers_utils, formatter), r)`, an invalid Jinja dynamic-dispatch pattern that is not valid usage of the `call` tag; neither macro was referenced anywhere in the codebase.
- Fixed the `ref()` override macro (`macros/schema/ref.sql`) to accept `package` and `version` arguments and forward them to `builtins.ref()`. Previously the macro only forwarded `model_name`, so any cross-package or versioned `ref()` call routed through this global override silently dropped the package/version context and resolved (or failed to resolve) against the wrong node.
- This surfaced as a hard failure under dbt Fusion (dbt 2.0), which also removed the legacy two-positional-argument form `ref('package_name', 'model_name')`. Callers depending on this package's `ref` override must now use the keyword form: `ref('model_name', package='package_name')`.
- Fixed `test_grants_idempotency` integration test macro: hardcoded `test_schema = 'PUBLIC'`, which caused CI failures with "Schema '...PUBLIC' does not exist or not authorized" once the test was wired into CI, since the CI Snowflake database has no accessible `PUBLIC` schema. Changed to use `target.schema`, which is always created by this project's own `dbt build` step.
- Fixed the `ref()` override signature: the `package` and `version` parameters added for cross-package/versioned ref support were inserted before `include_database`, silently breaking any existing caller using the previous positional form `ref('model_name', true)` (the `true` would bind to `package` instead of `include_database`). Reordered to `ref(model_name, include_database=false, package=none, version=none)`, preserving the original two-positional-argument compatibility while keeping `package`/`version` available as keyword arguments (per code review from Sourcery).
- Hardened `test_clean_macros` with two real, directly-asserted checks on the root-cause Snowflake casing behaviour (unquoted `SELECT ... AS alias` columns returned uppercase; `SHOW <OBJECT>` command columns returned lowercase) instead of relying solely on an unused `failures` list that could never actually fail (per code review from Sourcery). The remaining checks are explicitly documented as smoke tests (assert the macros don't raise, not their exact drop-selection output).

### Verified
- Verified the `ref()` fix against dbt-fusion 2.0.0-preview.218 with a local repro project confirming both same-package and cross-package `ref()` resolution.
- Confirmed Snowflake column-name casing behavior driving the Agate-access fixes above: unquoted `SELECT ... AS alias` results are returned uppercased by Snowflake, while `SHOW <OBJECT>` command output columns (e.g. `name`, `schema_name`) are lowercase. Verified this is identical on both dbt-core (1.11.12) and dbt Fusion (2.0.4) since it is Snowflake connector behavior, not engine-specific.
- Verified `flags.WHICH` values (`run-operation`, `compile`, `test`) are identical between dbt-core and dbt Fusion, confirming existing `flags.WHICH` guards throughout the grant/clean/task macros do not need changes.
- Ran `dbt parse` and `dbt compile` against `integration_tests/` on both dbt Fusion 2.0.4 and dbt-core 1.11.12 after all changes.
- Exercised `clean_schemas`, `clean_generic`, and the full new `test_clean_macros` suite live against Snowflake (dry-run only, no destructive DDL) on both engines, confirming identical, correct output.

### Added
- Added `dbt-fusion` as a second matrix leg in the `Integration Tests` GitHub Actions workflow (`.github/workflows/integration_tests.yml`), installing dbt Fusion via the official installer (`public.cdn.getdbt.com/fs/install/install.sh`) and running the same `dbt build` + macro unit tests against it, using a separate schema (`DBT_CI_TESTS_FUSION`) to avoid colliding with the dbt-core leg.
- Added `test_clean_macros` integration test macro (`integration_tests/macros/test_clean_macros.sql`) exercising `clean_schemas`, `clean_models`, `clean_functions`, `clean_data_metric_functions`, `clean_generic` (for `VIEW`, `TASK`, and `SECRET` object types), `clean_stale_models`, and `drop_views_in_schema_for_snapshots` live against Snowflake in `dry_run=true` mode, to catch regressions in `run_query()` result-row column access on both dbt-core and dbt Fusion.
- Wired `test_grants_helpers` and `test_grants_idempotency` into the CI workflow (previously only `test_has_matching_nodes` was run automatically).

## v1.0.10 - 2026-07-20 - Fix Partial Coverage Grant Skip Bug

### Fixed
- Fixed grant macros incorrectly skipping roles that had partial privilege coverage. If a role had the privilege on *some* objects in a schema (e.g. USAGE on 7 of 9 procedures), the remaining objects were never granted because the check only tested for *any* existing grant rather than *full* coverage.
- Now each macro counts granted objects per role and only skips when `granted_count >= total_count`. Affected macros: `grant_schema_procedure_usage_specific`, `grant_schema_operate_specific`, `grant_schema_monitor_specific`, `grant_schema_object_privileges`.

## v1.0.10 - 2026-07-15 - dbt build Context Support

### Fixed
- Fixed `execute_task` macro: referenced undefined variable `root_task` instead of the `task_name` parameter, causing task execution to fail.

### Changed
- All grant, share, task, clean, and dependency macros now execute during `dbt build` in addition to `dbt run` and `dbt run-operation`. Previously `dbt build` was not recognised as a valid execution context, causing all on-run-end hooks to silently skip.
- Added informational logging to `grant_database_usage` macro.
- Bumped version from 1.0.9 to 1.0.10

## v1.0.9 - 2026-06-26 - Conditional Grant Statements & Performance

### Changed
- **Performance**: `grant_schema_read_specific` now detects which object types exist in each schema and only issues grant statements for types that are present. Schemas with no objects of a given type no longer receive unnecessary `GRANT ... ON ALL` statements.
- **Performance**: `grant_schema_read_specific` uses count-based full coverage checking — compares the number of objects with the privilege granted vs total objects of that type. Only re-issues `GRANT ON ALL` when a new object was added that doesn't yet have the privilege. On steady-state runs (no new objects), zero grant statements are executed.
- **Performance**: `grant_schema_monitor_specific` and `grant_schema_operate_specific` now skip schemas that have no pipes or tasks, and only issue grants for the specific object types that exist.
- **Performance**: Object type detection uses bulk database-wide queries (`_grants_get_all_schema_object_types`) — 2 queries total instead of per-schema SHOW commands.
- **Performance**: `grant_internal_share_read` replaced per-schema `SHOW VIEWS` with a single bulk `information_schema.tables` query for all views across the database.
- Added helper macros: `_grants_get_schema_object_types`, `_grants_get_all_schema_object_types`, `_grants_get_schema_full_coverage`.
- Bumped version from 1.0.8 to 1.0.9

## v1.0.8 - 2026-06-25 - Grant SQL Quoting Fix

### Fixed
- Fixed SQL compilation error in grant macros caused by `tojson` Jinja filter producing double-quoted strings (`"ROLE_NAME"`) which Snowflake interprets as identifiers instead of string literals. Replaced with `join("', '")` pattern to produce correct single-quoted SQL strings (`'ROLE_NAME'`). Affected macros: `grant_schema_read`, `grant_schema_object_privileges`, and `_grants_get_schema_object_privs`.

### Changed
- Bumped version from 1.0.7 to 1.0.8

## v1.0.7 - 2026-06-25 - Grant Performance Optimization

### Changed
- Modified `grant_object` macro to be grant-only: it no longer revokes privileges from roles not in the supplied list or revokes non-desired privileges. The macro now only ensures the specified privileges are granted to the specified roles.
- **Performance**: `grant_schema_read_specific` now checks existing privileges via `information_schema.object_privileges` and `SHOW FUTURE GRANTS` before issuing statements. Schemas where all grants are already in place are skipped entirely.
- **Performance**: `grant_schema_monitor_specific` and `grant_schema_operate_specific` now skip roles that already have the required privilege and only issue `GRANT USAGE ON SCHEMA` when missing.
- **Performance**: `grant_schema_procedure_usage_specific` replaced O(n×m) per-procedure `SHOW GRANTS` calls with a single `information_schema.object_privileges` query per schema.
- **Performance**: `grant_schema_object_privileges` replaced per-object `SHOW GRANTS` calls with a single bulk `information_schema.object_privileges` query per schema.
- **Performance**: `grant_internal_share_read` and `grant_external_share_read` now check existing share grants via `DESC SHARE` upfront and skip schemas/objects that are already granted.
- **Performance**: `grant_share_read_specific_schema` now checks existing share state before issuing grants.
- Added helper macros `_grants_get_schema_object_privs`, `_grants_get_schema_grants`, and `_grants_get_future_grants` to `_helpers.sql` for bulk privilege state checking.
- Bumped version from 1.0.6 to 1.0.7

## v1.0.6 - 2026-06-23 - Database Clone Grant Ownership

### Added
- Added `database_clone_grant_ownership` macro to grant ownership of a cloned database and all its schemas, tables, and views to a specified role. Iterates over all schemas in the destination database (excluding INFORMATION_SCHEMA) and grants ownership on the schema, all tables, and all views to the target role with `COPY CURRENT GRANTS`.

### Changed
- Bumped version from 1.0.5 to 1.0.6

## v1.0.5 - 2026-06-16 - Grant OPERATE on Tasks to Applications

### Added
- Added `grant_operate_to_application` macro to grant OPERATE privilege on tasks matching a name prefix to specified application roles. Discovers tasks via `SHOW TASKS IN DATABASE`, reconciles existing grants (revoking from unlisted applications), and ensures database/schema USAGE is also granted.

### Changed
- Bumped version from 1.0.4 to 1.0.5

## v1.0.4 - 2026-05-21 - Unknown Member Boolean Cast Fix

### Fixed
- Fixed `unknown_member` macro: added explicit `::boolean` casts for `is_current`, `is_deleted`, and generic boolean columns to ensure correct type inference in Snowflake when generating unknown member rows.

### Changed
- Bumped version from 1.0.3 to 1.0.4

## v1.0.3 - 2026-05-16 - Data Metric Function Cleanup Support

### Added
- Added `clean_data_metric_functions` macro to reconcile dbt-defined Data Metric Functions (DMFs) against deployed DMFs in Snowflake and drop orphaned ones. DMFs are identified via `information_schema.functions` where `is_data_metric = 'YES'` and matched against dbt graph nodes with `config.materialized = 'data_metric_function'`.
- Added `data_metric_functions` as a supported `object_type` in the `clean_objects` orchestrator macro (included in the default list).

### Changed
- Modified `clean_functions` macro to exclude Data Metric Functions (`is_data_metric = 'NO'` filter) so DMFs are not incorrectly dropped by the regular function cleanup. DMFs are now handled exclusively by `clean_data_metric_functions`.
- Added `{% if execute %}` guards to all clean macros (`clean_functions`, `clean_generic`, `clean_models`, `clean_schemas`, `clean_stale_models`) to prevent `run_query()` and `graph.nodes` access during parsing or docs generation.
- Bumped version from 1.0.2 to 1.0.3

## v1.0.2 - 2026-05-12 - Clean Functions Signature Fallback Fix

### Fixed
- Fixed `has_matching_nodes` macro: the types-only fallback comparison was only extracting types from the dbt side while comparing against the original Snowflake signature which still contained parameter names. This caused UDFs with DEFAULT parameters (e.g. `target_timezone STRING DEFAULT 'Pacific/Auckland'`) to be incorrectly dropped, because the Snowflake signature `(TARGET_TIMEZONE VARCHAR)` includes parameter names that didn't match the dbt types-only signature `(varchar)`. The fallback now extracts types from both sides before comparing.

### Changed
- Bumped version from 1.0.1 to 1.0.2

## v1.0.1 - 2026-05-10 - Function Signature Matching Fix

### Fixed
- Fixed `has_matching_nodes` macro: Snowflake `information_schema.functions` returns type-only signatures (e.g. `(VARCHAR)`) but dbt parameters include names and DEFAULT clauses (e.g. `target_timezone STRING DEFAULT 'Pacific/Auckland'`). Added type-only fallback comparison that strips parameter names and DEFAULT clauses before matching. This prevents UDTFs/functions with DEFAULT parameters from being incorrectly dropped as orphans.
- Fixed `has_matching_nodes` macro: multi-line parameters (from YAML block scalars or SQL config strings with newlines/tabs) now correctly normalised via `collapse_whitespace` helper -- newlines and tabs are replaced with spaces then iteratively collapsed, handling arbitrarily long runs of whitespace.
- Fixed `has_matching_nodes` and `clean_functions` macros: type extraction now uses `extract_param_type` helper which collects all tokens between the parameter name and `DEFAULT` keyword, correctly handling compound types with parenthesised precision like `NUMBER(15, 2)` or `VARCHAR(100)`.
- Fixed `clean_functions` macro: fallback argument extraction failed on type-only Snowflake signatures because `argument.split(' ')[1]` is out of bounds when the argument is a single type word like `varchar`. Now uses shared helper macros for consistent handling.
- Added `collapse_whitespace`, `split_params`, and `extract_param_type` helper macros in `macros/clean/_helpers.sql` to share whitespace normalisation, parenthesis-aware parameter splitting, and type extraction logic between `has_matching_nodes` and `clean_functions`.

### Changed
- Bumped version from 1.0.0 to 1.0.1

## v1.0.0 - 2026-05-04 - Major Release

### Breaking Changes
- Removed `dbt-labs/dbt_utils` package dependency. This package now has **zero external dependencies** beyond dbt-core. The `generate_surrogate_key` null sentinel value changed from `_dbt_utils_surrogate_key_null_` to `_surrogate_key_null_`. If you rely on exact hash reproducibility with the old sentinel, set `var('surrogate_key_treat_nulls_as_empty_strings', true)` or update downstream comparisons.

### Added
- Macro documentation for `generate_surrogate_key` and `unknown_member` in modelling.yml
- Macro documentation for `grant_external_share_read`, `grant_agent_usage`, `grant_semantic_views_privileges`, and `grant_semantic_views_privileges_specific` in grants.yml
- Macro arguments for `drop_views_in_schema_for_snapshots` in pre-hooks.yml
- Confirmed dbt Fusion compatibility across all macros
- Integration test project (`integration_tests/`) with 3 test models and 22 assertions covering all pure SQL expression macros (checks, modelling, parse)

### Fixed
- Fixed `to_date` macro: extra closing parenthesis caused syntax error (`TO_DATE(col), 'fmt')` -> `TO_DATE(col, 'fmt')`)
- Fixed `first_day_of_month` macro: referenced undefined variables `extract_year`/`extract_month` instead of parameters `s_year`/`s_month`
- Fixed `last_day_of_month` macro: same parameter name bug as `first_day_of_month`
- Fixed `get_populated_string_value` macro: used double-quoted empty string `""` which Snowflake treats as an identifier; changed to single-quoted `''`
- Fixed invalid macro argument types across YAML docs to use dbt-supported types (`ref` -> `string`, `TEXT` -> `string`, `text` -> `string`, `number` -> `string`, `Array` -> `list[string]`, `object` -> `any`/`optional[list[string]]`/`relation`). Resolves all `dbt1506` warnings.
- Fixed `has_matching_nodes` macro: `node.config.parameters` failed to find parameters stored under `node.config.meta.parameters` in dbt graph nodes, causing functions/UDTFs with meta-defined parameters to be incorrectly identified as orphans and dropped. Now falls back through `config.meta.parameters` -> `config.parameters` -> `''`.
- Fixed `has_matching_nodes` macro: `selectattr("config.override_name", ...)` never matched because Jinja2's `selectattr` does not support dotted-path nested attribute lookups. Replaced with manual loop and safe `config.get("meta", {}).get("override_name", ...)` access. This prevents functions using `override_name` from being dropped as orphans.

### Changed
- Bumped version from 0.3.12 to 1.0.0
- Widened `require-dbt-version` to `>=1.3.0, <3.0.0` to support dbt Fusion (2.x)
- Updated README with comprehensive macro reference, variable documentation, and dbt Fusion compatibility notes

## v0.3.12 - 2026-04-30 - Share Reads

- Limiting the macro `grant_share_read` to the current database

## v0.3.11 - 2026-03-24 - External Share Permissions & Internal Stage Cloning

- refactored the _grants_collect_schemas macro to accept schema_names and is_exclude_list parameters, and updated related grant macros for consistency and improved functionality.
- added new macro `grant_external_share_read`  to apply `select` permissions on all tables and views for specified schemas
- modified the macro `database_clone` to optionally allow for the cloning of internal stages

## v0.3.10.6 - 2026-03-19 - Clean up Semantic Views/Agents

* modified macro `clean_objects` to cater for removing Semantic Views and Snowflake Agents

## v0.3.10.5 - 2026-03-10 - Function / Procedure Bulk Grant fix

* modified macro `grant_schema_object_privileges` to to esnure schema is passed correct to the helper macros
* modified macro `get_functions` and `get_procuedures` to ensure the correct handling of arguments

##v0.3.10.4 - 2026-03-09 - Function / Procedure Bulk Grant fix

* modified macro `grant_schema_object_privileges` to correct append arguments to functions and procedures

## v0.3.10.3 - 2026-03-09 - Bulk Grants

* modified macro `grant_schema_object_privileges` to ignore in_built functions and procedures

## v0.3.10.2 - 2026-02-26 - Bulk Grants

* added macro `grant_schema_object_privileges` to be able to apply permissions to all objects within a schema to a role

## v0.3.10.1 - 2026-02-12 - Grant Application Select

* added macro `grant_object_application` to apply the required permissions on the provided object to an application
* updated macro `grant_schema_read` to only process `ROLE` and not `APPLICATION` grant statements

## v0.3.10 - 2026-02-10 - Grant Shares

* added macro `grant_internal_share_read` to apply `select` permissions on all tables and views
* added macro `create_internal_share` which will create a share that allows unsecured objects and grants reference usage on downstream databases
* updated macro `has_matching_nodes` to cater for line breaks in the arguments being passed in
* updated version of `dbt_utils` to 1.3.3

## v0.3.9.1 2025-07-10 - Tag Doc Fix

* fixed issue where tag documentation was not being rendered correctly

## v0.3.9 2025-06-10 - Grant Object For Procedures

* added macro `grant_procedure_usage` to enable the ability to grant usage of a stored procedure to a role

## v0.3.8.5 2025-08-25 - Grant Usage to Application

* added grant usage to application for `sp_sync_` in the `grant_privileges` macro
* fixed issue with `clean_generic` macro not handling `file formats` and `network rules` correctly causing them to be dropped at the end of a dbt run

## v0.3.8.4 2025-08-22 - Materialized View Handling

* added handling for materialized views in the `clean_models` macro

## v0.3.8.3 2025-07-30 - Grant Fixes

* updated macro `get_grant_functions_ownership_sql` to fix issue with parameterless function signature not being returned correctly
* added additional logging to `grant_object` macro to ensure that the correct parameters are being passed

## v0.3.8.2 2025-07-15 - Grant Fixes

* added additional logging to `grant_object` macro to ensure that the correct parameters are being passed

## v0.3.8.1 2025-07-25 - Stored Procedure Grants

* updated macro `get_grant_procedure_ownership_sql` to fix issue with parameterless procedure signature not being returned correctly

## v0.3.8 2025-07-23 - Grant Modifications

* updated `grant_database_ownership` to include the only grant ownership to a role if the role is not already the owner
* updated `grant_schema_ownership` to include the only grant ownership to a role if the role is not already the owner

## v0.3.7 2025-04-30 - Tagging

 * updated macro `apply_meta_as_tags` to enable the ability to apply meta as tags based on definitioins defined within the Monitiorial Data Governance Native App. `_type` is now replaced with `_classification` instead of `_data` and added in mapping of `default_mask` to `default_mask_value`

## v0.3.6 - 2025-04-09 - tasks

 * added macro `execute_task` to enable the ability to execute a task at the end of a run

## v0.3.5.1 - 2025-01-03 - Minor Fixes
 * updated dynamic table model cleaning
 * removed quote from depends_on_ref statement
 * added in run-operation for monitior grants
 * added in dynamic table into read specifics
 * updated depends_on_ref and depends_on_source to cater for dbt-core 1.9 changes
 * get_merge_statement updated to cater for dbt-core 1.9 changes

## v0.3.5 2024-11-18 - Atomic Unit Test Removed

 * removed the macros relating to the atomic unit test as they are no longer required

## v0.3.4 2024-10-31 - Privileges Fixes

 * modified macro `grant_database_ownership` - fixed issue with the macro where ownership was not being granted correctly
 * modified macro `grant_integration_ownership` - fixed issue with the macro where ownership was not being granted correctly
 * modified macro `grant_integration_usgae` - fixed issue with the macro where ownership was not being granted correctly
 * modified macro `grant_schema_ownership` - fixed issue with the macro where usage was not being granted correctly
 * updated `dbt_utils` package to version 1.3.0

## v0.3.3 2024-07-18 - Integration, Network Rules and Secrets

* added macro `grant_integration_ownership` to enable the ability to grant ownership of an integration
* added macro `grant_integration_usage` to enable the ability to grant usage access to an integration
* modified macro `grant_schema_read` to include shares when granting permissions
* modified macro `grant_schema_ownership` to include network rules, secrets and shares when granting permissions
* modified macro `clean_objects` to include network rules and secrets when cleaning objects
* modified macro `clean_generic` to fix schema column positioning for secrets
* modified macros `depends_on_ref` and `depends_on_source` to cater for issues found in dbt-core 1.8
* modified macro `grant_share_read` to only include `OUTBOUND` shares

## v0.3.2 2024-05-15

* modified macros `depends_on_ref` and `depends_on_source` to cater for issues found in dbt-core 1.8

## v0.3.1 2024-03-17

* added macro `create_share` to enable the ability to create a share
* added macro `grant_share_read` to enable the ability to grant a share to an account
* modified `grant_schema_read` to exclude shares when revoking permissions
* modified `grant_database_usage` to take into account shares
* modified `grant_database_usage` to specify to revoke grants or not

## v0.3.0.1 2024-02-15

* Fixed macros `depends_on_ref` and `depends_on_source` to cater for change in dbt behaviour

## v0.3.0 2024-02-15

* Added the ability to grant and revoke access to a role
* Macros added:
    - `grant_database_ownership`
    - `grant_database_usage`
    - `grant_object`
    - `grant_privileges`
    - `grant_schema_monitor`
    - `grant_schema_operate`
    - `grant_schema_onwership`
    - `grant_schema_read`
    - `database_clone`
    - `database_destroy`
    - `schema_clone`

## v0.2.5 2024-01-10

* added macro `enable_dependent_tasks` to enable the ability to enable dependant tasks from a root task
* added query helper macros:
    - `get_populated_array`
    - `get_populated_array_value_as_string`
    - `get_populated_array_value_as_number`
    - `get_populated_numeric_value`
    - `get_populated_string_value`
    - `string_epoch_to_timestamp_ltz`
    - `string_epoch_to_timestamp_ntz`
    - `unknown_member`

## v0.2.4.9 2023-12-20

* corrected naming for `model_contains_tag_meta` macro from `model_columns_contains_tag_meta`
* updated `get_merge_statement` macro to remove the `begin;` and `commit;` statements as they are not required

## v0.2.4.8 2023-12-12

* added macro `apply_meta_as_tags` to enable the ability to apply meta as tags to a table or a view
* added macro `model_columns_contains_tag_meta` to enable the ability to check if a model contains meta data for a column
* added macro `set_column_tag_value` to enable the apply the meta data to a column

## v0.2.4.7 2023-11-01

* added macro `drop_table_if_exists` to enable the ability to drop a table if it exists - designed for dynamic tables.

## v0.2.4.6 2023-10-02

* add macro `drop_view_if_exists` to enable the ability to drop a view if it exists - designed for dynamic tables.

## v0.2.4.5 2023-09-05

* added macro `target_lag_environment` and `target_warehouse_environment` to enable the ability to target a different environment for the lag and warehouse

## v0.2.4.4 2023-08-16

* updated macro `clean_objects` to remove dynamic tables as necessary

## v0.2.4.3 2023-08-11

* updated macro `get_default_merge_statement` and `get_merge_statement` to cater for the case where the source is not a native dbt component (eg stream)
* update `dbt_utils` to use version `1.1.1`

## v0.2.4.2 2023-06-22

* updated macro `clean_objects` to enable a list of environments that should be executed in instead of boolean dry_run flag

## v0.2.4.1 2023-06-08

* updated marco `clean_generic` to cater for monitorial objects
* updated macro `drop_objects` to have message about dry run statements

## v0.2.4 2023-05-18

 * updated macro `get_merge_statement` to allow the destnation schema to be specified
 * added macro `get_default_merge_statement` to allow the use of the merge statement which is non vendor specific

## v0.2.3 2023-04-19

* updated macro `clean_objects` so to enable easier configuration instead of boolean flags
* updated unit test macros to process null's correctly

## v0.2.2 2023-02-10

* updated macro `clean_objects` so that it is able to remove file formats and alerts from snowflake

## v0.2.1 2023-01-31

* added macro `generate_surrogate_key` so that it doesn't include whitespace which appears in the dbt-utils version

## v0.2.0 2023-01-12

* Upgraded project to be compatible with dbt v1.3.2
* Removed reliance on dbt logging which is being depricated
* updated generate_schema_name macro to cater for subfolders in sources for ease of navigating but provides it at the schema level otherwise
* new macros added:
    * dimension_id
    * last_day_of_month
    * first_day_of_month
    * to_date
    * string_to_num
    * num_to_date
    * null_to_empty_string

## v0.1.9 2022-09-09

* Add ability to remove items from a database which are not part of the dbt project

## v0.1.8 2022-08-26

* Added ability to test stored procedures and user defined functions

## v0.1.7 2022-08-18

* Added ability to create external tables

