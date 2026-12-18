# Source-to-target (ELT) flow authoring

Body fields for a `source_to_target` (`river_type`) data flow — the source→warehouse/lake ELT pattern. This reference carries the field grammar to author a body from scratch; you do not need an existing flow to copy.

**Start from a real example where one exists.** The public examples repo holds working request bodies keyed `{custom_report|predefined}/{source}/{report}/{target}/{post,get}.json`. Fetch one by substituting a key into a complete raw URL — this one resolves, and is the pattern to copy:

```
https://raw.githubusercontent.com/RiveryIO/data-integration-sources-examples/main/data_integration_sources_examples/examples/custom_report/s3/csv/snowflake/post.json
```

`raw.githubusercontent.com` serves **files only**: truncating that URL to any directory level returns 404, so never try to list a directory from it. To discover which `{source}/{report}/{target}` triples exist, use the Git Trees API — one unauthenticated call, complete and untruncated:

```
https://api.github.com/repos/RiveryIO/data-integration-sources-examples/git/trees/main?recursive=1
```

Target directory names are not always the target `api_name`: `bq` and `bigquery` both appear, as do `postgres` and `postgres_rds`, though only `bigquery` and `postgres_rds` are real `api_name`s. Search the tree listing for the source rather than assuming the path.

Find the nearest `{source}/{report}/{target}` triple and adapt it — that is faster and more reliable than assembling from this grammar, and it is the only place connector-specific `additional_settings` keys are written down. This file explains what the fields mean and where the traps are; the repo is authoritative on shape, and where the two disagree the repo wins. Like every source this skill points to, the repo is best-effort accurate and can have flaws: when a created flow reads back differently from what you sent, believe what the platform stored.

Assemble the JSON and create it with `bdi-flow.sh create --body <file.json>`. The body requires a top-level `metadata` object (e.g. `description`) — omitting it fails with HTTP 422 (`missing body.metadata`); its `river_status` is ignored here, since a new source-to-target flow is forced `disabled` at create (see Create-time behavior).

It also requires a top-level **`settings`** object, on the same footing — omitting it fails with HTTP 422 (`missing body.settings`). `settings` carries `run_timeout_seconds` (nullable) and a `notification` block; copy the block from any example verbatim rather than sending a bare `{}`.

**Column mapping is optional.** `target.single_table_settings.mapping` and `target.additional_settings.source_mapping` can both be left as empty arrays, and the loader maps the columns itself. The examples populate them with explicit column lists, which makes them look mandatory; they are not. Author them only when you need to pin types, or to flag a merge key with `is_key` (see Match/merge keys, where an empty `modified_columns` behaves differently from a populated-but-keyless one).

Keep first creations bare-bones and confirm the result in the BDI console before building on them.

## Contents

- Choosing extraction and load modes
- Load-shaping patterns
- Source schema discovery
- Connector discriminator
- Source run type
- S3 sources
- Load-mode fields
- `extract_method` (extraction)
- `merge_method` (load strategy)
- Incremental extraction
- Match/merge keys
- Target types
- File-zone (S3) targets
- Rivery metadata columns
- Schema drift
- PostgreSQL RDS load mechanism
- Create-time behavior
- Recipe (Blueprint) REST sources
- Jira Issue report sources
- Before you create or activate
- Worked examples

## Choosing extraction and load modes

Decide the flow's shape before filling fields.

Extraction follows the source table. No column that reliably marks when a row last changed → full extract (`extract_method: all`) every run; incremental is not available. A reliable high-water column — an `updated_at`/`modified` timestamp, or a monotonic id — → incremental (`extract_method: incremental`) keyed on it. Where the source exposes a change stream, log-based CDC (`extract_method: log`) is the real-time option (see `cdc.md`).

Change volume tempers that choice, because incremental carries per-run overhead. As rough guidelines, not platform thresholds: below ~5% of rows changing per run, incremental with a keyed merge; ~5–30%, incremental extraction rebuilding the affected partitions; above ~30%, a full reload is usually cheaper than incremental.

Load mode follows intent: a current-state table → `merge` on a key (upsert); an immutable event or log stream → `append`; a disposable full refresh → `overwrite`. Field-level mechanics for each are below.

Schedule via the top-level `schedulers[]` array — each entry `{cron_expression, is_enabled}`, a 5-field cron interpreted in UTC. Schedule off-peak for periodic loads (e.g. `0 2 * * *`) to avoid warehouse contention; reserve minute-level frequency for CDC. Since a new source-to-target flow is created `disabled` (below), an enabled schedule only begins firing once the flow is activated.

## Load-shaping patterns

Common target-shaping patterns and what each requires. If the target lacks a pattern's required columns, flag the gap to the user rather than silently applying the pattern.

| Pattern | Use when | Requires on the target |
|---|---|---|
| SCD Type 1 (latest only) | keep only each row's current value | natural key |
| SCD Type 2 (history) | prior versions must be preserved | natural key + `valid_from` + `valid_to` + `is_current` |
| Deduplication | source delivers duplicate rows | a dedup key |
| Late-arriving updates | source revises rows after first load | `updated_at` + merge predicate on the key |
| Merge by `updated_at` | high-volume incremental current-state | `updated_at` + natural key |
| Idempotency | source can redeliver the same event | a dedup/event key |

SCD-1, deduplication, late-arriving, and merge-by-`updated_at` are expressed through the keyed `merge` load below. SCD-2 additionally needs the flow to populate the history columns on the target — confirm they exist before choosing it.

If your agent platform supports subagents and the user prefers that workflow, you may offer to run this design step in one. It is optional — authoring is interactive, and the surrounding session context is usually an advantage, so default to reasoning through it inline.

## Source schema discovery

`tables[].details.modified_columns[]` carries the source table's columns. Read them from the source with `bdi-connection.sh columns <connection-id> --datasource <api-name> --schema <schema>`, which returns every column of every table in the schema — see `references/data_discovery.md` for its inputs and the fields it returns. `bdi-connection.sh tables` is not a substitute: it returns only cursor-eligible columns (see Incremental extraction), so text and boolean columns never appear. Where `columns` doesn't cover a source, take the column names from the user or the source's DDL, or build that source in the console once and pull the flow with `bdi-flow.sh get` to operate from here (the console-then-pull fallback Blueprint sources use, below).

## Connector discriminator

The source and target connector types are set by a discriminator `name` — `properties.source.name` and `properties.target.name` — which must be the lowercase `api_name`, not the title-cased label `bdi-connection.sh list` shows (e.g. `mysql`, not `MySQL`). A non-canonical value is rejected with HTTP 422 `union_tag_invalid`. The top-level `source.name` propagates into the per-table discriminator at `schemas[].tables[].details.additional_source_settings.source_type`, so a bad top-level value surfaces as a per-table error there. Take the canonical name from `bdi-connection.sh source-types`/`target-types` (which return `api_name`s), not from the connection `list` label.

To resolve the discriminator for a specific connection, match its `connection_type` (the machine slug from `bdi-connection.sh get`, or `connection_type_id` from `list`) against the `connection_type` of a `source-types` entry whose `segment` includes `source`, and take that entry's `api_name`. The slug is frequently not the `api_name` — `snowflake_src` resolves to `snowflake` — and one slug can carry both a source and a target entry (a `postgres` connection resolves to the source entry's `postgresql`, not the target-only `postgres_rds`), which the `source` segment filter disambiguates. A slug whose only entries lack the `source` segment is target-only and has no source discriminator.

The source name for PostgreSQL is `postgresql`, spelled out — distinct from the target-side `postgres_rds`. The run types accept different, barely-overlapping source-name sets, so resolve the name for the run type you are authoring (see Source run type); a name from the wrong set is rejected with HTTP 422 listing the supported one. An entry with a null `api_name` (Treasure Data, Firebolt) has no discriminator and cannot be named in a flow body.

## Source run type

### Choosing the run type — native first, custom report last

Do not start from the run type you find an example for. Work down this order and take the first that applies; a source modelled natively gives per-table selection, incremental cursors and CDC that a custom report cannot:

1. **Native (`multi_tables`)** — the source's `api_name` appears in the spec's per-table `source_type` discriminator mapping (`components.schemas` → the `*TableAdditionalSourceSettings` union): `mysql postgresql oracle mongodb mssql mariadb vertica elasticsearch bigquery snowflake redshift salesforce hubspot coupa datahub blueprint boomi_for_sap netsuite_analytics successfactors native_connector`.
2. **`predefined_report`** — the source's `bdi-connection.sh source-types` entry has `data_source_type_settings.support_predefined_reports: true`.
3. **`regular`** (custom report) — only when neither of the above holds.

Two fields that look like they answer this and do not:

- **`SourceTypeEnum` is not the test.** It carries eight members with no per-table schema — `s3 shopify shopify_graphql facebook_ads tiktok google_sheets greenhouse sapconcur` — so a source can sit in that enum and still have no `multi_tables` shape. `s3` is the worked case: it is in `SourceTypeEnum`, and it is custom-report-only. Test against the discriminator mapping instead.
- **`support_custom_table` and `is_native` mean something else.** `support_custom_table` is `false` for `s3`, which is custom-report-only; `is_native` is `false` for `mysql`, which is native. Neither tracks the run type — ignore both for this decision.

Worked results: `mysql`/`postgresql`/`hubspot`/`salesforce` → native. `jira`/`shopify`/`stripe` → `predefined_report`. `s3`/`zendesk` → `regular`.

**The examples repo's `predefined/` directory is not authoritative for run type.** `predefined/s3/all_predefined_reports/snowflake/post.json` contains `"run_type": "regular"`. Read the `run_type` in the body, never infer it from the path.

### The three shapes

`source.run_type` selects one of three river shapes, and they differ in more than a label:

| `run_type` | Shape | Table selection |
|---|---|---|
| `multi_tables` | A native database source — the common case. | Tables enumerated and selected under `schemas[]`, each block tagged `multi_tables`. |
| `regular` | A **custom-report** river: exactly **one** report from a SaaS or file source (Jira, Shopify, Facebook Ads, S3, GCS, email, FTP/SFTP and many more). | None. `schemas` is `[]`; the single output table is named by `target.table_name`. |
| `predefined_report` | A **predefined** river: **all** of a source's predefined reports in one flow. | One block per report under `schemas[]`, each tagged `predefined_report`. |

A source can offer both the `regular` and `predefined_report` shapes — Jira, Facebook Ads and Intercom all do — so pick the one matching what the user asked for: one named report, or everything the connector predefines.

### Run-type field rules

Any unrecognized `run_type` value collapses to `regular`. `predefined_report` is stored as sent rather than collapsing, and its report tables sit under `schemas[]` like a `multi_tables` source, not on the target (see Jira Issue report sources for the Issue table's required block). An S3 source is `regular` and stores its file settings in `source.additional_settings`, with no `report` key (see S3 sources).

### `additional_settings` on a `regular` source

`source.additional_settings` is **not** empty for a `regular` source. It is where the **report selection** and the source's own extraction options live — without it the body names no report and cannot run. What it must omit is `cdc_override`, `connection_id`, `datasource_id`, and `run_type`; any of those is rejected with HTTP 422 (`Fields: '…' should not be in additional_settings for run_type='regular'`, naming the offending keys present). That prohibition covers those four keys only — it is not a rule that the object stays `{}`.

The Jira `project` report:

```json
"additional_settings": {
  "connection_type": "jira",
  "report": "project",
  "extract_method": "all",
  "time_period": "",
  "start_date": null,
  "end_date": null,
  "utc_offset": 0,
  "interval_time": "dont_split",
  "keep_raw_customfields": false,
  "use_strict_datatypes": false,
  "is_fields_description_content_string": false,
  "required_mapping_flag": false
}
```

`report` (the report's lowercase machine name) and `extract_method` are the load-bearing pair. Everything else is connector-specific — `keep_raw_customfields` is a Jira concept, `data_level` and `report_columns` are Facebook Ads ones — so **take the block from that connector's own example rather than assuming this set transfers**. The console's label for a report is not its machine name; `https://github.com/RiveryIO/data-integration-sources-examples` under `custom_report/{source}/{report}/` is what gives you the value.

The per-table discriminator `run_type_and_datasource` carries the tags `multi_tables` and `predefined_report` — the two run types that populate `schemas[]`. A `regular` river has no table blocks, so it never carries this discriminator at all.

## S3 sources

An S3 source (`source.name: s3`, `run_type: regular`) carries its settings in `source.additional_settings`. `file_path` is the folder and `file_pattern` the file within it:

```json
"source": {
  "name": "s3",
  "connection_id": "<aws-connection-id>",
  "run_type": "regular",
  "additional_settings": {
    "bucket": "my-bucket",
    "file_path": "incoming/",
    "file_pattern": "orders.csv",
    "file_type": "csv",
    "extract_method": "all",
    "copied_files": "remain_original"
  }
}
```

On the source, use `bucket`/`file_path`, not `bucket_name`/`file_path_prefix` (`bucket_name` is the S3 target's key; see File-zone (S3) targets); the wrong keys are accepted and activate, then fail at run with `expected string or bytes-like object`.

`extract_method` here is the source-level field (see `extract_method` (extraction)). An S3 source has no per-table entry, so this is the field to set.

## Load-mode fields

Three distinct fields carry the load configuration; they are not interchangeable, and the older `load_type` / `full_load` / `incremental` / `append` vocabulary does not appear in these bodies:

- `extract_method` — how rows are read from the source.
- `loading_method` — how rows are written to the target: `overwrite`, `append`, or `merge`.
- `merge_method` — the merge/load strategy when `loading_method` is `merge`.

An insert-only (append) load paired with incremental extraction never updates existing rows — each changed source row lands as an additional row, so the target retains every historical version and grows without bound. That is correct for an append-only event/log table; for a current-state table use `merge` with a key column instead.

## `extract_method` (extraction)

Enum for a `multi_tables` table: `all`, `incremental`, `log`, `change_tracking`, `system_versioning`. Any other value there is rejected with HTTP 422 (it is not silently demoted). `log` selects log-based CDC — see `cdc.md`. Exception: a Jira Issue report table takes `increment` (see Jira Issue report sources).

`extract_method` appears in two places in the flow body: per table in `tables[].details` (alongside the cursor containers below), and at source level in `properties.source.additional_settings`. The two are stored independently — writing one does not change the other — and the source-level field can read back as `increment` rather than `incremental` after a write. `increment` also appears as a **sent** per-table value in the examples repo (`predefined/jira/all_predefined_reports/`), so for a predefined-report table prefer the spelling the connector's own example uses. Set and read the per-table field. A source-level value left unset defaults to `all`, regardless of how the tables extract. Exception: for `extract_method: log`, the source-level and per-table values must both be `log` at create — a per-table `log` with the source-level field unset is rejected with HTTP 422 (see `cdc.md`).

Switching a table to `extract_method: all` requires clearing its `incremental_field` in the same body — leaving both is rejected with HTTP 422 (`Incremental field cannot be set if extract method is 'all'`).

## `merge_method` (load strategy)

`merge_method` is **target-type-specific**; the valid set depends on the target:

- Snowflake: `switch_tables`, `delete_insert`, `merge`.
- PostgreSQL (`postgres_rds`): `delete_insert`, `insert_on_conflict`.

Other targets (e.g. Redshift) carry their own set. For a target other than Snowflake or PostgreSQL, confirm its accepted `merge_method` before relying on one — a wrong value is rejected at create with HTTP 422.

`merge_method` sits in two places — on the target block and in each table's `additional_target_settings` — and they read back differently. Omit it on the target block and the server fills the value in; omit it per-table and it is stored as `null`. Set both, so the stored body names the method each table loads with.

Exception: a `knowledge_hub` target carries no `merge_method` in either place.

## Incremental extraction

For a database source, discover a table's cursor candidates with `bdi-connection.sh tables <connection-id>`: each table lists its cursor-eligible columns in `increment_columns[]` (name, type, `incremental_type`).

When `extract_method` is `incremental`, the cursor type is one of `datetime`, `runningnumber`, `epoch`, `row_version`. The type is **not** a directly settable field — sending an `incremental_type` field is rejected (`extra_forbidden`). Instead the type is implied by which interval container is populated in the table details: `date_range` (datetime), `running_number`, or `epoch`.

- A `running_number` container carries `start_value`, `end_value`, `rows_in_chunk`, and `include_end_value`; sending just `{"start_value": 0}` is accepted, and the API fills in the remaining fields.
- A `datetime` incremental requires an explicit `start_date`. A null start activates but fails at run time ("no start date/time set") — the cursor does not self-seed. The `date_range` container also accepts `days_back` (a rolling N-day window) and `include_end_value` (end-inclusive window). `start_date` accepts `"YYYY-MM-DD HH:MM:SS"` and normalizes it on the way in, so a read-back returns the ISO-8601 form (`"2026-01-01T00:00:00.000+0000"`); PUTting that normalized form back is also accepted, which keeps a read-modify-write roundtrip stable.
- The cursor auto-advances: each run's start value becomes the prior run's end value. The high-water mark for a datetime cursor persists in `date_range.start_date`.
- By default a failed run does **not** advance the cursor, so a rerun re-covers the same window. Setting `update_increment_on_failures: true` (in `date_range`, default `false`) advances the cursor even on failure, which can skip the failed window's data — leave it off unless you specifically want that.
- The extraction window is half-open `[start, end)` — start-inclusive, end-exclusive.
- `extract_method: incremental` with an `incremental_field` set but **none** of the interval containers populated is rejected at create/edit with HTTP 422 (`Missing interval details of date_range / running_number / epoch...`) — not accepted-and-idle. Populate one of the containers above, or switch `extract_method` to `all` or `log`.

## Match/merge keys

Per-table column metadata lives under `tables[].details.modified_columns[]`. The match/merge-key flag on a column is `is_key` (snake_case), uniformly — there is no camelCase `isKey` variant. Columns may also carry `is_rivery_metadata` and `cluster_key` (merge-key ordering).

A `merge` load with no column flagged `is_key` is accepted silently — no error at create and none at run — and what happens next depends on how `modified_columns` was authored. Populated columns with no `is_key` flag load INSERT-only on an incremental extract — even when the source table has a primary key — so each run re-appends the extracted rows and duplicates accumulate silently. An entirely empty `modified_columns` instead has the loader auto-map the table and derive the merge key from the source's primary key (observed on MSSQL), upserting correctly — the generated MERGE and its `key_columns` are visible in the run log. When populating columns, always flag a key: use a NOT NULL column — typically the primary key — or a composite whose columns are all NOT NULL, since a nullable key can't reliably match (NULL never equals NULL).

## Target types

The available target types are account- and region-scoped. Enumerate the live set with `bdi-connection.sh target-types` rather than relying on a frozen list. The target discriminator value for PostgreSQL RDS is `postgres_rds` (see Connector discriminator).

Each target requires specific fields at the top level of the target block. The validator keys these off `target.name` before it checks the connection, so a missing field returns a precise `Field <X> is required for <target>`:

| Target (`name`) | Required top-level target fields |
|---|---|
| `snowflake` | `database_name` + `schema_name` |
| `bigquery` | `dataset_id` |
| `redshift`, `databricks`, `azure_synapse_analytics`, `azure_sql`, `postgres_rds` | `schema_name` |
| `athena` | `schema_name` + `bucket_name` |
| `onelake` | `workspace_name` + `lakehouse_name` |

A `knowledge_hub` target loads a Boomi Knowledge Hub knowledge base. Its target block is owned by the boomi-knowledgehub skill (`references/knowledge_hub_target.md`); author the target from there and the rest of the body from this file. If boomi-knowledgehub isn't available, say so and stop authoring the flow; don't guess the block.

## File-zone (S3) targets

An S3 file-zone target's keys are flat siblings on the target block — there is no `settings`/`file_zone_settings` sub-object. `path` is required (omitting it → HTTP 422 `Field required` at `target.s3.path`). Other siblings: `bucket_name` (string), `partitioned_kind` (partition granularity), `fz_loading_mode` (`auto-period` or `custom`), and `convert_file_type`.

`partitioned_kind` accepts `by_day`, `by_hour`, or `by_minute`; other values are rejected with HTTP 422. The partition suffix (e.g. `date=YYYYMMDD/` for `by_day`) is applied at runtime when data is written — `path` is stored verbatim, and the API appends neither the granularity token nor a trailing slash on save.

The default platform-managed file zone may not satisfy data-residency rules — when a requirement names GDPR, HIPAA, SOC 2, or a specific region, point the target at your own S3/GCS/Azure Blob in that region rather than the default zone.

## Rivery metadata columns

`properties.target.additional_settings.use_rivery_metadata` (boolean) controls whether per-row lineage columns are appended to the target table. When on, the loader appends three columns: `_rivery_last_update` (load timestamp), `_rivery_river_id` (flow cross_id), `_rivery_run_id` (run id). These are loader-generated — they never appear in `modified_columns`, and per-column `is_rivery_metadata` stays null.

Caveat: the column names/types above apply to a PostgreSQL warehouse target. Do not assume identical names on Snowflake/BigQuery/Redshift — verify per target. On an S3 append target (no warehouse loader) the `_rivery_*` columns do not apply.

## Schema drift

On a merge load, source schema changes are handled additively by default:

- A new source column is added to the target; rows that predate it are back-filled with NULL.
- A dropped source column is retained in the target and back-filled with NULL from then on — it is not deleted.
- A renamed source column is handled as drop-plus-add: the new name is added and the old name is retained, so both columns persist.
- A dot (`.`) in a source column name is unsupported and can cause errors or unexpected behavior — remove or replace dots in column names before loading.

## PostgreSQL RDS load mechanism

BDI loads a PostgreSQL RDS target via S3-staged `aws_s3.table_import_from_s3`. The only target-side prerequisite is `CREATE EXTENSION aws_s3` on the target database; BDI supplies the managed-bucket credentials. There is no direct/JDBC load mode for this target.

## Create-time behavior

A newly created source-to-target (and CDC) flow is forced to `disabled` regardless of the body — activate it with `bdi-flow.sh activate` once the source/target connections are reachable.

An edit to an `active` flow leaves it active and immediately runnable — no re-activation is needed after an edit. `last_activated` reads back null after an edit (it tracks which version was activated, and an edit mints a new version); that is cosmetic — the run gate keys off `river_status`.

## Recipe (Blueprint) REST sources

A Blueprint REST source is authored as a **console recipe**, not through the river body. The river references the recipe by a `recipe_id` that the BDI console mints (`source_type: blueprint`); the recipe's own configuration — pagination, authentication, and break/stop conditions — lives in the console and is not reachable from the river API. So this source kind can't be authored end-to-end from JSON here: have the user build the recipe in the console and supply its `recipe_id`, then reference it in the flow body and operate the flow from here.

## Jira Issue report sources

A Jira Issue report is a predefined-report source: `source.run_type: predefined_report`, with one table under a schema named `no_schema`. `bdi-connection.sh tables` returns no items for a Jira connection, so take the project keys from the user. The source and schema blocks:

```json
"source": {
  "name": "jira",
  "connection_id": "<jira-connection-id>",
  "run_type": "predefined_report",
  "additional_settings": {
    "connection_type": "jira",
    "quote": "\"",
    "fz_partition": "d",
    "fz_batched": true,
    "delimiter": ",",
    "source_format": "NEWLINE_DELIMITED_JSON",
    "extract_method": "all",
    "report": "issue"
  }
},
"schemas": [{
  "name": "no_schema",
  "tables": [{
    "run_type_and_datasource": "predefined_report",
    "details": {
      "is_selected": true,
      "target_table": "jira_issue",
      "table_name": "predefined_issue",
      "report": "issue",
      "datasource_id": "jira",
      "projects": [{"id": "PROJ", "name": "PROJ"}],
      "excluded_projects": [],
      "extract_method": "increment",
      "interval_by": "fields_updated",
      "interval_type": "datetime",
      "interval_time": "dont_split",
      "time_period": "date_range",
      "start_date": "<window start, e.g. 2026-01-01 00:00:00>",
      "last_days": 0,
      "utc_offset": 0,
      "expand": ["changelog", "transitions"],
      "keep_raw_customfields": true
    }
  }]
}]
```

A Jira Issue report table uses its own flat per-table shape, so the `extract_method` enum and the cursor-container rules in Incremental extraction don't apply to it: per-table `extract_method` is the literal `increment` (not `incremental`), and the date window is flat fields in `details` (`time_period`, `start_date`, `interval_by`) with no `date_range` container and no `incremental_field`. Keep every key as shown and change only `projects`, `target_table`, and `start_date`.

A per-table block in another shape can be accepted and activated, and the run ends `succeeded` without calling Jira: `tasks` is empty, nothing is written, and `error_description` reads `Done With Warning: All tables are currently running. Wait until at least one table will end its loading and try again.` Check `bdi-flow.sh tasks <flow-id> <run-id>` after the first run rather than trusting the status. The same warning also has other causes (see `troubleshooting.md`).

The run's JQL is built from `projects` and the date window only. The run is incremental from `start_date`, which advances to each run's end; a per-table `extract_method` of `all` is accepted but does not make it a full extract. `custom_query` is stored but not applied, so it does not filter the extract.

## Before you create or activate

A quick pass over the body catches the silent-failure cases documented above:

- A `merge` load has a merge key: at least one NOT NULL column flagged `is_key` when `modified_columns` is populated, or `modified_columns` left entirely empty so the loader derives the key from the source primary key — a populated-but-keyless merge re-appends rows on every incremental run with no error.
- An incremental extract, other than a Jira Issue report, has both an `incremental_field` and one populated interval container — otherwise the write is rejected with HTTP 422.
- CDC uses `extract_method: log` — configured any other way it silently degrades to a full or incremental extract.
- A Jira Issue report's per-table block keeps every key shown in Jira Issue report sources, with only `projects`, `target_table`, and `start_date` changed — another shape runs `succeeded` with no data.
- `append` is paired with incremental extraction only for a genuinely append-only target — otherwise the table grows without bound.
- A `regular` (custom-report) source names its report in `source.additional_settings.report`, using the connector's lowercase machine name from the examples repo — not the console's label. A body without it names no report and cannot run.
- OAuth / browser-consent sources already exist in the console — they can't be created through the flow API.
- Target string columns are sized to fit the longest source value they'll receive.
- Target numeric columns keep the source's precision — use `DECIMAL`/`NUMERIC`, not `FLOAT`/`DOUBLE`, for money and other exact values.
- Source and target discriminator names are the lowercase `api_name` (see Connector discriminator).

## Worked examples

Four bodies to mirror. All create `disabled` (a source-to-target flow is forced disabled at create); activate with `bdi-flow.sh activate` once the source and target connections are reachable. Replace the `<...>` placeholders with real connection ids and names.

### Native database source → Snowflake (full extract)

A PostgreSQL table loaded whole into Snowflake on each run — `run_type: multi_tables`, per-table `extract_method: all`, `loading_method: overwrite`. The source table is selected under `schemas[]`; `modified_columns` is left empty to take the table's full column set. `source.additional_settings` is left empty: the API derives `source_type` from `source.name` and the connection, and `datasource_id`/`connection_type` sent here are discarded.

```json
{
  "name": "Postgres to Snowflake — orders",
  "type": "source_to_target",
  "metadata": {
    "description": "Full load of orders into Snowflake"
  },
  "settings": {
    "run_timeout_seconds": 43200
  },
  "schedulers": [],
  "properties": {
    "properties_type": "source_to_target",
    "source": {
      "name": "postgresql",
      "connection_id": "<postgresql connection id>",
      "run_type": "multi_tables",
      "additional_settings": {}
    },
    "target": {
      "name": "snowflake",
      "connection_id": "<snowflake connection id>",
      "loading_method": "overwrite",
      "database_name": "DEMO_DB",
      "schema_name": "PUBLIC",
      "additional_settings": {}
    },
    "schemas": [
      {
        "name": "public",
        "tables": [
          {
            "run_type_and_datasource": "multi_tables",
            "details": {
              "is_selected": true,
              "name": "orders",
              "target_table": "orders",
              "extract_method": "all",
              "incremental_field": null,
              "date_range": null,
              "running_number": null,
              "epoch": null,
              "modified_columns": [],
              "additional_source_settings": { "source_type": "postgresql" },
              "additional_target_settings": { "target_loading": "overwrite", "target_type": "snowflake" }
            }
          }
        ]
      }
    ]
  }
}
```

### Native database source → Snowflake (incremental cursor, keyed merge)

The current-state counterpart to the example above: only rows whose `updated_at` moved are extracted, and they upsert into the existing target table instead of replacing it. Diff it against the full-extract body — the connections and table selection are identical, and only the extract/load machinery and the schedule change.

Three things move together, each covered in its own section above: `extract_method: "incremental"` with an `incremental_field` and exactly one populated interval container (see Incremental extraction), `loading_method: "merge"` with a `merge_method` in both positions (see `merge_method` (load strategy)), and an `is_key` column (see Match/merge keys). Before you create or activate walks all three.

Each `modified_columns` entry requires only `is_selected` and `name`. `type` is optional and stored as `null` when omitted, as here. If you populate it, take the value from `bdi-connection.sh columns` (see `data_discovery.md`) rather than writing a target DDL type by hand.

```json
{
  "name": "Postgres to Snowflake — orders (incremental merge)",
  "type": "source_to_target",
  "metadata": {
    "description": "Upsert changed orders into Snowflake on an updated_at cursor"
  },
  "settings": {
    "run_timeout_seconds": 43200
  },
  "schedulers": [
    { "cron_expression": "0 2 * * *", "is_enabled": true }
  ],
  "properties": {
    "properties_type": "source_to_target",
    "source": {
      "name": "postgresql",
      "connection_id": "<postgresql connection id>",
      "run_type": "multi_tables",
      "additional_settings": {}
    },
    "target": {
      "name": "snowflake",
      "connection_id": "<snowflake connection id>",
      "loading_method": "merge",
      "merge_method": "merge",
      "database_name": "DEMO_DB",
      "schema_name": "PUBLIC",
      "additional_settings": {}
    },
    "schemas": [
      {
        "name": "public",
        "tables": [
          {
            "run_type_and_datasource": "multi_tables",
            "details": {
              "is_selected": true,
              "name": "orders",
              "target_table": "orders",
              "extract_method": "incremental",
              "incremental_field": "updated_at",
              "date_range": {
                "start_date": "<cursor start, e.g. 2026-01-01 00:00:00>",
                "update_increment_on_failures": false
              },
              "running_number": null,
              "epoch": null,
              "modified_columns": [
                { "is_selected": true, "name": "id", "is_key": true },
                { "is_selected": true, "name": "customer_id" },
                { "is_selected": true, "name": "order_total" },
                { "is_selected": true, "name": "status" },
                { "is_selected": true, "name": "updated_at" }
              ],
              "additional_source_settings": { "source_type": "postgresql" },
              "additional_target_settings": { "target_loading": "merge", "target_type": "snowflake", "merge_method": "merge" }
            }
          }
        ]
      }
    ]
  }
}
```

The schedule is `is_enabled: true` here, but the flow is still created `disabled` — an enabled schedule only begins firing once you activate.

### Custom-report (SaaS) source → Snowflake

A Jira `project` report loaded into a single Snowflake table — `run_type: regular`, one river, one report. The report is named by `source.additional_settings.report`; the one output table by `target.table_name`; there is no `schemas[]` selection.

```json
{
  "kind": "main_river",
  "type": "source_to_target",
  "name": "Jira to Snowflake — project",
  "metadata": {
    "description": "Jira Project custom report into Snowflake"
  },
  "properties": {
    "properties_type": "source_to_target",
    "source": {
      "name": "jira",
      "connection_id": "<jira connection id>",
      "run_type": "regular",
      "cdc_settings": null,
      "additional_settings": {
        "connection_type": "jira",
        "report": "project",
        "extract_method": "all",
        "time_period": "",
        "start_date": null,
        "end_date": null,
        "utc_offset": 0,
        "interval_time": "dont_split",
        "keep_raw_customfields": false,
        "use_strict_datatypes": false,
        "is_fields_description_content_string": false,
        "required_mapping_flag": false
      }
    },
    "target": {
      "name": "snowflake",
      "connection_id": "<snowflake connection id>",
      "table_name": "jira_project",
      "database_name": "DEMO_DB",
      "schema_name": "PUBLIC",
      "loading_method": "overwrite",
      "merge_method": "switch_tables",
      "additional_settings": {}
    },
    "schemas": []
  },
  "settings": {
    "run_timeout_seconds": null,
    "notification": {
      "warning":       { "email": "{DEFAULT_EMAIL_GROUP}", "is_enabled": false, "execution_time_limit_seconds": null },
      "failure":       { "email": "{DEFAULT_EMAIL_GROUP}", "is_enabled": false, "execution_time_limit_seconds": null },
      "run_threshold": { "email": "{DEFAULT_EMAIL_GROUP}", "is_enabled": false, "execution_time_limit_seconds": 0 }
    }
  },
  "schedulers": []
}
```

Notes on this body:

- Use this shape for Jira only when the user asked for one named report. Otherwise the run-type precedence above makes Jira a `predefined_report` source (`support_predefined_reports: true`).
- `kind: "main_river"` is present on every example in the repo.
- `settings` is required — a body without it is rejected with HTTP 422.
- The real examples also carry `target.single_table_settings` (column mapping), `target.file_zone_settings`, and a `fz_path` staging path in both `additional_settings` blocks. They are omitted here as the bare-bones first creation; `required_mapping_flag: false` leaves the loader to map columns itself. If a create 422s naming one of them, add it back from the connector's example.
- `merge_method` alongside `loading_method: overwrite` is harmless.

### Predefined-reports source → Snowflake

The other SaaS shape: `run_type: predefined_report` ingests **all** of a connector's predefined reports in one river, one table block per report, each tagged `run_type_and_datasource: predefined_report` and named by `details.target_table`. An abbreviated Jira body:

```json
{
  "kind": "main_river",
  "type": "source_to_target",
  "name": "Jira to Snowflake — all predefined reports",
  "metadata": { "description": "All Jira predefined reports into Snowflake" },
  "properties": {
    "properties_type": "source_to_target",
    "source": {
      "name": "jira",
      "connection_id": "<jira connection id>",
      "run_type": "predefined_report",
      "additional_settings": {
        "connection_type": "jira",
        "report": "project",
        "extract_method": "all",
        "required_mapping_flag": true,
        "interval_time": "dont_split"
      }
    },
    "target": {
      "name": "snowflake",
      "connection_id": "<snowflake connection id>",
      "table_name": "<prefix>",
      "database_name": "DEMO_DB",
      "schema_name": "PUBLIC",
      "loading_method": "merge",
      "merge_method": "switch_tables",
      "additional_settings": {}
    },
    "schemas": [
      {
        "name": "no_schema",
        "tables": [
          {
            "run_type_and_datasource": "predefined_report",
            "details": {
              "is_selected": true,
              "target_table": "project",
              "table_name": "predefined_project",
              "table_status": "tracked",
              "extract_method": "all",
              "interval_time": "dont_split",
              "time_period": "date_range",
              "start_date": "2026-06-09 00:00:00",
              "last_days": 3
            }
          },
          {
            "run_type_and_datasource": "predefined_report",
            "details": {
              "is_selected": true,
              "target_table": "issue",
              "table_name": "predefined_issue",
              "table_status": "tracked",
              "extract_method": "increment",
              "interval_type": "datetime",
              "interval_by": "fields_updated",
              "interval_time": "dont_split",
              "time_period": "date_range",
              "start_date": "2025-05-20 00:00:00",
              "last_days": 3
            }
          }
        ]
      }
    ]
  },
  "schedulers": []
}
```

Note the incremental table (`issue`) uses `extract_method: "increment"` with `interval_type`/`interval_by` — a different cursor grammar from the `date_range`/`running_number`/`epoch` containers a `multi_tables` database source uses. Read the connector's own example before assuming either applies.

Before creating from this body, add the top-level `settings` block from the custom-report body above — a body without `settings` is rejected with HTTP 422.
