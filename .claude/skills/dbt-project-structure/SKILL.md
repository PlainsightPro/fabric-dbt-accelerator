---
name: dbt-project-structure
description: >
  Use when adding, moving, renaming, or reviewing the placement of models in a
  dbt project — deciding which layer a model belongs to (landing, staging,
  intermediate, ADS, gold), naming it, choosing its materialization, or setting
  path-level defaults in dbt_project.yml. Applies Plainsight's Bronze/Silver/Gold
  layering conventions. Not for writing the SQL body itself (see dbt-sql-style).
---

# dbt Project Structure

Source of truth: [`docs/technical-guidelines/dbt/project-structure.md`](../../../docs/technical-guidelines/dbt/project-structure.md)

## Golden rule

Folders describe **what problem the models solve**, not who wrote them. Keep dbt's
default top-level skeleton (`models/`, `snapshots/`, `tests/`, `macros/`,
`analyses/`, …) — organize *within* those directories, never rename or reshuffle them.

## Where does this model go?

Ask in order. Stop at the first "yes".

| Question | Layer | Folder | Name | Materialization | Medallion |
|---|---|---|---|---|---|
| Does raw data need preprocessing before it's queryable (external tables, CDC, JSON/Parquet parsing, incremental-only ingestion)? | Landing *(optional)* | `models/bronze/landing/<source>/` | `lnd_<source>__<entity>` | `external` or `view` | Bronze |
| Is this a 1:1 rename/cast/normalize of a single `source()` table? | Staging | `models/bronze/staging/<domain>/` | `stg_<system>__<entity>` | `view` | Bronze |
| Is this reusable business logic shaping inputs for ADS (joins, filters, flattening)? | Intermediate | `models/silver/intermediate/` | `int_<entity>_<action>` | `view` | Silver |
| Is this a harmonized cross-source entity other teams should build on (SCD, survivorship, enrichment)? | ADS | `models/silver/ads/` | `ads_<entity>` | `incremental` (`merge`) | Silver |
| Is this consumed directly by BI or ML? | Gold | `models/gold/marts/` | `dim_<entity>` / `fact_<entity>` | `table` | Gold |

These patterns are **enforced**, not advisory: `dbt-bouncer.yml` checks each one
at `severity: error`, so a mis-named model fails CI. The double underscore in
`stg_<system>__<entity>` separates the source system from the entity, so
`stg_sales__order_lines` is unambiguous where `stg_sales_order_lines` is not.

**Skip landing entirely** when staging can reference `source()` directly. Don't create
the folder "just in case".

Materializations come from `dbt_project.yml` path defaults — bronze `view`,
silver `view` with ADS overridden to `incremental`, gold `table`. Two of those
are deliberate and worth not "optimizing" away:

- **Intermediate is `view`, not `ephemeral`.** An ephemeral model is inlined as a
  CTE into its children, so it vanishes from query history and cannot be
  inspected or profiled on its own. The view costs nothing to store and keeps
  each step debuggable.
- **Gold is `table`, not `view`.** A Power BI Import or Direct Lake model needs
  materialized storage, and gold is the stable, contracted artifact. A gold view
  re-runs its whole lineage on every report query.

For column names, types, and which layer casts, see
[dbt-column-conventions](../dbt-column-conventions/SKILL.md).

## Hard rules per layer

- **Staging**: exactly one model per `source()` table, and it is the **only** model
  allowed to read that source — so when the source renames a column, exactly one
  model breaks and the fix is one line. Rename, cast, normalize — **never join or
  aggregate**. Group folders by domain so `dbt build --select tag:sales` and
  `--select models/bronze/staging/sales+` both work intuitively.
- **Intermediate**: verbs carry intent — `int_product_category_enriched`. Don't
  duplicate staging logic or pre-compute presentation metrics here. A staging
  model that needs a join is really an intermediate model.
- **ADS**: this is the reusable interface Gold consumes. `dbt snapshot` models live here.
  Contracts, tests, and ownership go in `_models.yml` beside the models.
- **Gold**: keep transformations light — expose curated tables, don't re-implement ADS
  logic. A gold model that is getting long has an intermediate model hiding in its
  middle. Every gold model enforces a contract, so each column needs a declared
  `data_type`.

### Which layer may do what

CI enforces the first two rows; the rest are review rules.

| | `source()` | `ref()` | Join | Aggregate | Rename + cast |
|---|---|---|---|---|---|
| Bronze staging | exactly one | seeds only | no | no | **yes** |
| Silver intermediate | no | yes | yes | yes | no |
| Silver ADS | no | yes | yes | yes | no |
| Gold | no | yes | key lookups | yes | exceptions only |

"Rename + cast" belongs to bronze alone — the reasoning is in
[dbt-column-conventions](../dbt-column-conventions/SKILL.md#where-casting-happens).

## Reference tree

```
models/
├─ bronze/
│  ├─ landing/                      # optional
│  │  └─ sales/
│  │     ├─ _sources.yml
│  │     └─ lnd_sales__orders.sql
│  └─ staging/
│     ├─ _models.yml                # descriptions, tests
│     └─ sales/
│        ├─ _sources.yml            # definitions, freshness, owner metadata
│        ├─ stg_sales__orders.sql
│        └─ stg_sales__customers.sql
├─ silver/
│  ├─ intermediate/
│  │  ├─ int_product_category_enriched.sql
│  │  └─ _models.yml
│  └─ ads/
│     ├─ ads_customer.sql
│     └─ _models.yml                # contracts, ownership, tests
└─ gold/
   ├─ _exposures.yml                # Power BI reports and other consumers
   └─ marts/
      ├─ dim_customer.sql
      ├─ dim_date.sql
      ├─ fact_sales.sql
      └─ _models.yml
```

## YAML placement

- `_sources.yml` sits **beside the staging models it describes** — with freshness,
  descriptions, and source-level tests.
- `_models.yml` sits **per folder**, so business context and ownership stay synchronized
  with the transformations.
- Never centralize YAML into one top-level file. Colocation is the convention.

## Tags

Apply tags for lineage groups and cadence (`["stripe"]`, `["incremental"]`, `["daily"]`)
so targeted runs like `dbt run --select tag:finance` work. Tag names become orchestrator
contracts — see the `dbt-run-and-selectors` skill before renaming one.

## Checklist before you finish

- [ ] Model is in the layer folder its *content* justifies, not the one that was convenient.
- [ ] Filename matches the layer's naming pattern (kebab is for docs; models are snake_case).
- [ ] Materialization comes from a `dbt_project.yml` path default where possible, not an
      inline `{{ config() }}` override.
- [ ] A `_models.yml` entry exists in the same folder with description, owner, and tests.
- [ ] Staging models don't join, and read exactly one source that no other model reads.
- [ ] Gold models don't re-derive ADS logic, and every gold column has a `data_type`.
- [ ] Column names and casts follow [dbt-column-conventions](../dbt-column-conventions/SKILL.md).
- [ ] Any tag you introduced is one an orchestrator or selector can rely on.
- [ ] `dbt-bouncer --only manifest_checks` passes.
