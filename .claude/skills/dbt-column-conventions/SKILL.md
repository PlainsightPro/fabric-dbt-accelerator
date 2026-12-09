---
name: dbt-column-conventions
description: >
  Use when naming columns in a dbt model, choosing a column's data type, or
  deciding which layer casts it — the sk_/fk_/dk_ key prefixes, date keys,
  timestamp and unit suffixes, unknown-member rows, and the source_loaded_at /
  dbt_batch_id provenance columns. Applies Plainsight's column-level conventions
  across bronze, silver, and gold. Not for naming the model or choosing its
  folder (see dbt-project-structure).
---

# dbt Column Conventions

Source of truth: [`docs/technical-guidelines/dbt/project-structure.md`](../../../docs/technical-guidelines/dbt/project-structure.md)

A model's column list is its contract. Names and types are what downstream
consumers bind to, so both are decided deliberately and in one place per concern.

Everything is lowercase `snake_case`. Fabric Warehouse collations are
case-insensitive but case-preserving, so mixed casing works right up until
someone writes it differently.

## Keys

**Key columns are prefixed, so a key is identifiable as one from its name alone
and all keys sort together in a column list.** Three prefixes, each with one
meaning:

| Prefix | Role | Type | Example |
|---|---|---|---|
| `sk_<entity>` | **Surrogate key** — the row's own identity, hashed by `surrogate_key_bigint()` | `bigint` | `sk_customer` on `dim_customer` |
| `fk_<entity>` | **Foreign key** — a reference to another entity's `sk_`, same type as its target | `bigint` | `fk_customer` on `fact_sales` |
| `dk_<entity>` | **Durable key** — the stable natural identifier the source issues, and smart integer date keys | `varchar` / `int` | `dk_customer`, `dk_order_date` |

Non-key columns are never prefixed: `order_number`, `full_name`,
`net_sales_amount`.

This follows the `meta` run-log star schema, which already defines `sk_` as the
`surrogate_key_bigint()` hash and `dk_` as the durable identifier — see the
header of `macros/log_run_results.sql`.

### Deliberately not used

- **`pk_`** — in this project the surrogate key *is* the primary key, so `pk_`
  and `sk_` would be two spellings of one concept. `sk_` says more: it tells you
  the value is derived, not issued by the source.
- **`bk_`** — a synonym for `dk_`. One spelling per concept, and the repo already
  spells it `dk_`.
- **Suffixes (`_pk`, `_key`)** — the existing bronze/silver/gold models still use
  these. They are the convention being replaced; see *Migration status* below.

### Rules that follow

- **Surrogate keys come from `surrogate_key_bigint()`**, never from
  `row_number()` or a raw hash expression. The macro owns field normalisation,
  so a key is identical in every run and every environment — which a
  `row_number()` key on a rebuilt table is not. Read the macro's header before
  changing a key: altering normalisation silently rotates every stored key.
- **A key keeps one name from the layer that mints it all the way to gold.**
  `sk_customer` is `sk_customer` in `stg_sales__customers`, `ads_customer` and
  `dim_customer` alike. The prefix changes only when the *role* changes: the
  same value is `fk_customer` on a fact, because there it is a reference rather
  than an identity.
- **Facts join dimensions on `fk_<entity>` = `sk_<entity>`, never on `dk_`.**
  The durable key stays on the dimension for traceability. Hashed keys survive a
  re-key in the source system without breaking a Power BI relationship, and they
  keep source identifiers out of the reporting layer.
- **`dim_date` is keyed on `dk_date`, not `sk_date`** — a smart integer key
  (`20250115`) rather than a hash, because the value is meaningful, sorts
  correctly, and is readable in a query. Facts reference it as
  `fk_<role>_date`, which makes role-playing dates explicit:
  `fk_order_date`, `fk_ship_date`. Join on the integer, not on a `date`: it is
  faster than a date relationship and the join is explicit.

### Unknown members

Every gold dimension carries an unknown member so a fact row with no match is
still countable:

- `sk_<entity>` = `0`
- `dk_<entity>` = `'UNKNOWN'`, and other text columns `'Unknown'`
- **every other column null**, including `dbt_batch_id`

Null rather than a dummy number or a sentinel date, so the row cannot skew a
sum or stretch an axis in a report. Build it as its own CTE and `union all` it
onto the known members — see `dim_customer` for the shape.

Facts then resolve a missing key to `0` rather than leaving it null, so the
relationship always lands on a real dimension row:

```sql
coalesce(fk_customer, 0) as fk_customer
```

A null foreign key in Power BI lands in a hidden blank row that silently changes
totals; `0` lands on a row that says "Unknown" on the page.

## Attributes

- **Timestamps** end in `_at`: `created_at`, `updated_at`, `source_loaded_at`.
  State the timezone in the column description — a timestamp whose zone is only
  known to whoever wrote the model is a bug waiting for a daylight-saving
  boundary.
- **Dates** end in `_date`: `order_date`.
- **Durations and resolutions** carry their unit: `lead_time_days`,
  `net_sales_amount`. A number whose unit lives only in a description gets
  summed with the wrong one eventually.
- **Booleans are booleans**, named for the true case: `is_cancelled`. `'Y'`/`'N'`
  strings push the translation into every downstream measure.
- **Money columns name one currency each**, stated in the description. A
  reporting-currency figure is a separate, separately named column produced by a
  conversion model.
- **Enum columns** get `accepted_values` in the YAML. Normalise case in bronze
  (`upper(...)`) so the accepted set has one spelling.

## Provenance: the two columns, and what each answers

Every model carries both from bronze through to gold. They answer different
questions and must not be conflated.

**`source_loaded_at`** — when ingestion wrote this row into the source
lakehouse, read from the source's `_loaded_at`. This answers *how fresh is the
data*. It is carried through unchanged and **never recomputed**: once a model
drops it or replaces it with something local, the answer is gone for good.

**`dbt_batch_id`** — the `invocation_id` of the bronze run that ingested the
row, stamped by `audit_column()` in bronze staging and passed through as an
ordinary column by silver and gold. This answers *which run produced this row*.

`dbt_batch_id` is a batch identifier rather than a second timestamp on purpose.
The `on-run-end` hook writes one row per node per invocation to
`meta.fct_dbt_runs`, so a single join recovers `run_started_at`, `target_name`
and `dbt_command` for any row in the warehouse. A duplicated timestamp column
would carry one of those facts and could drift from the run log; a foreign key
into it cannot.

```sql
-- which run produced these rows, and when did it start?
select f.order_number, r.run_started_at, r.target_name, r.dbt_command
from gold.fact_sales as f
inner join meta.fct_dbt_runs as r
    on f.dbt_batch_id = r.invocation_id
```

**The gap between the two is the signal.** A table rebuilt this morning from a
feed that stopped last week has a fresh run and an old `source_loaded_at`. Put
`source_loaded_at` on the report page as "data as of …" — it turns "the numbers
look wrong" into "the data is from last Tuesday", a much shorter conversation.

Two cautions:

- **Do not name a run-time column `updated_at`.** dbt reserves that name: the
  snapshot `timestamp` strategy takes `updated_at` to mean *when the source row
  last changed*, and `dbt_updated_at` on a snapshot means the same. A run time
  under that name would be read as a source-change timestamp by any snapshot
  later built on the table. `updated_at` is the source's column and nothing else.
- **Before renaming either provenance column, check the incremental filters.**
  The silver ADS models filter on `updated_at` read back from `{{ this }}`.
  Point an incremental filter at a batch id or a load stamp instead of the
  source's change timestamp and the model quietly loads almost nothing — no
  error, no failing test.

A model built only from a seed has no `source_loaded_at`, because there is no
ingestion stamp to pass through. Say so in its description.

## Where casting happens

**Bronze staging casts. Nothing downstream restates a type.**

Bronze staging is the only layer that casts a pass-through column, and it casts
every column it selects — this is where the warehouse's type for each column is
decided, as close to the source as the project can get it:

```sql
-- models/bronze/staging/sales/stg_sales__orders.sql
select
    {{ surrogate_key_bigint(["'sales'", 'order_id']) }} as sk_sales_order,
    cast(order_id as varchar(50)) as dk_sales_order,
    cast(customer_id as varchar(50)) as dk_customer,
    cast(order_date as date) as order_date,
    upper(cast(status as varchar(50))) as status,
    cast(_loaded_at as datetime2(6)) as source_loaded_at,
    {{ audit_column() }}
from source_data
```

Silver and gold then pass those types through unrestated. A downstream model
casts in **three cases only**:

1. **A literal it introduces** — the unknown-member row in a gold dimension,
   `cast('Unknown' as varchar(100)) as country_name`.
2. **A calculated or function-derived column** — a `case` expression, a
   `datediff`, a `sum()`. See `country_name` in `ads_customer`.
3. **A deliberate type change, with a comment saying why** — e.g. narrowing a
   `decimal(18,6)` staging column to `decimal(18,2)` in a fact.

### Why a pass-through cast is worse than no cast

It hides drift. Suppose the source widens its order identifier from
`varchar(50)` to `varchar(100)`. With a re-cast in silver, the cast converts it
back, every test passes, and the build stays green while rows are silently
truncated. Without the cast, the new type flows into gold, the enforced contract
compares it against the declared `data_type`, and the build fails naming the
column and both types.

So in gold the **YAML guards the type and the SQL does not restate it**: every
column has a `data_type` under `contract: enforced: true`, and the model body
just selects it. A cast in the model body would defeat the contract you are
paying for.

`data_type` strings are compared as text against what the warehouse reports.
Copy them from the warehouse rather than guessing — `varchar` and `varchar(50)`
are one type to Fabric and two different strings to the contract check.

## Migration status

**The `sk_`/`fk_`/`dk_` prefixes are the target convention. The existing
bronze, silver and gold models have not been migrated yet** — they still use the
older suffix form (`sales_order_pk` in bronze/silver, `customer_key` in gold).
Only the `meta` run-log tables are already compliant.

So when you read an existing model you will see the old form, and you should not
"fix" it in passing. Renaming a gold column is a breaking change to:

- the `data_type` and `constraints` entries in `models/gold/marts/_models.yml`,
  which carry enforced contracts;
- any Power BI semantic model bound to those column names, which dbt cannot see
  and will not warn about;
- the `unique_key` config on every incremental ADS model.

Migrate a whole model chain in one change, or not at all. A half-migrated
warehouse where `fact_sales.customer_key` joins `dim_customer.sk_customer` is
worse than either convention consistently applied.

New models follow the prefixes.

## Checklist

- [ ] Every key column is prefixed `sk_`, `fk_` or `dk_`, and no non-key column is.
- [ ] `sk_` values come from `surrogate_key_bigint()`; the same key keeps one
      name across layers, changing prefix only when its role changes to `fk_`.
- [ ] Facts join dimensions on `fk_ = sk_`, with `coalesce(fk_..., 0)`; durable
      keys stay on the dimension.
- [ ] Every gold dimension has an unknown member: `sk_` = `0`, `dk_` =
      `'UNKNOWN'`, everything else null.
- [ ] Timestamps end `_at` with the timezone in the description; durations and
      amounts carry their unit.
- [ ] `source_loaded_at` and `dbt_batch_id` are carried through unchanged, and
      no run-time value is named `updated_at`.
- [ ] Bronze staging casts every column; silver and gold restate a type only for
      a literal, a derived column, or a commented deliberate change.
- [ ] Every gold column has a `data_type` in `_models.yml` and no matching cast
      in the SQL.
