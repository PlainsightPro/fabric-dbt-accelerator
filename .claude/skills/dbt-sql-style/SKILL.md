---
name: dbt-sql-style
description: >
  Use when writing or editing the SQL body of a dbt model, a macro, or a Jinja
  expression — CTE structure, config block placement, aliasing, explicit column
  lists, DRY extraction into macros or dbt_utils, and dbt_project.yml config
  inheritance. Applies Plainsight's dbt SQL style guide. Not for deciding which
  folder a model belongs in (see dbt-project-structure).
---

# dbt SQL Style & Configuration

Source of truth: [`docs/technical-guidelines/dbt/sql-style-and-configuration.md`](../../../docs/technical-guidelines/dbt/sql-style-and-configuration.md)

## Model file skeleton

Every model follows this shape:

```sql
{{ config(unique_key = 'sk_sales_order') }}

with

-- Import: one CTE per dependency, so every input is visible without reading the body
orders as (

    select * from {{ ref('stg_sales__orders') }}

    {% if is_incremental() %}
        -- lookback window, so rows that change after creation are revisited
        where updated_at >= (
            select dateadd(day, -{{ var('incremental_lookback_days', 3) }},
                           coalesce(max(updated_at), '1900-01-01'))
            from {{ this }}
        )
    {% endif %}

),

-- Logic: derive the columns this model introduces
final as (

    select
        sk_sales_order,
        dk_sales_order,
        fk_customer,
        order_date,
        status,
        -- derived, so this model owns the cast
        cast(datediff(day, order_date, shipped_date) as int) as lead_time_days,
        updated_at,
        source_loaded_at,
        dbt_batch_id
    from orders

)

select * from final
```

Two things that example is *not* doing, both deliberate:

- It does not re-cast `dk_sales_order`, `order_date` or `status`. Bronze staging
  already set those types, and a pass-through cast would hide upstream drift —
  see [dbt-column-conventions](../dbt-column-conventions/SKILL.md#where-casting-happens).
- It does not compute its own load timestamp. `source_loaded_at` and
  `dbt_batch_id` are carried through unchanged from bronze; a
  `current_timestamp` here would mean "when did this query run", which is not a
  fact about the row.

## Rules

| Rule | Do | Don't |
|---|---|---|
| **Config first** | Open with `{{ config(...) }}` (or a short comment), then a blank line before the first CTE | Bury config mid-file or scatter it |
| **CTE runway** | Order CTEs sources ➜ transformations ➜ final projection; short comment above each major block | Nest subqueries |
| **One exit point** | End with a single `final` CTE, then `select * from final` | Multiple trailing selects or a bare final query |
| **Explicit columns** | List every column | `select *` — except the closing `select * from final` and import CTEs, where `select * from {{ ref(...) }}` is the convention |
| **Aliases** | explicit `as`, lowercase `snake_case`, at least 3 characters and named after the thing (`orders`, `line_totals`); alias each `ref()`/`source()` exactly once | single-letter aliases like `a`, `b`, `t1`; implicit aliases |
| **Keywords** | **lowercase** keywords, functions, types and literals | UPPERCASE or mixed case |
| **Joins** | Each join on its own line, indented under the `from` | joins trailing on the same line |
| **Group by** | List the columns explicitly | `group by 1, 2` |
| **Line length** | ≤ 120 characters, for Git-friendly diffs | long one-liners |
| **Casting** | Bronze staging casts; downstream casts only literals, derived columns, and commented deliberate changes | re-casting a pass-through column |
| **Constants** | Read runtime toggles from `var()` / `env_var()` | hardcode dates, environments, thresholds |

The case and aliasing rules are not preferences — `.sqlfluff-ci` sets
`capitalisation_policy = lower` for keywords, functions, types and literals, and
`aliasing.table = explicit`. Uppercase keywords **fail the lint stage**. Run
`sqlfluff fix models` from the `dbt/` folder to fix most violations
automatically, and always review the diff.

## DRY — before writing a transformation

Ask, in order:

1. Have I seen this pattern before in this project? → extract a macro.
2. Can a vetted `dbt_utils` macro do it? → use it instead of writing your own.
3. Should this be a `ref()`'d model rather than repeated logic? → build it once in ADS.
4. Will other models need this logic? → macro or model, not copy-paste.

```sql
-- macros/cents_to_dollars.sql
{% macro cents_to_dollars(column_name) %}
    {{ column_name }} / 100.0
{% endmacro %}
```

```sql
-- vetted community macros beat hand-rolled ones
select
    {{ dbt_utils.safe_divide('revenue', 'order_count') }} as avg_order_value
from orders
```

Don't reinvent the wheel — dbt Labs vets a set of open-source packages. Pin every version
in `packages.yml`; never float a range.

**One deliberate exception on this project: surrogate keys.** Use
`surrogate_key_bigint()`, *not* `dbt_utils.generate_surrogate_key()`. The project
macro returns a `bigint` rather than hex text, and owns its field normalisation so
a package release cannot silently rotate every stored key. The reasoning is in
the macro's header — read it before changing anything about key generation.

Background: [DRY — Don't Repeat Yourself](../../../docs/technical-guidelines/architectural-principles/dry-dont-repeat-yourself.md).

## Configuration inheritance

Set defaults **high** in `dbt_project.yml` and override only when genuinely necessary:

The project's own hierarchy, which mirrors the folder tree one-for-one:

```yaml
models:
  fabric_dbt_accelerator:
    bronze:
      +materialized: view
      +tags: ['bronze']
      staging:
        sales:
          +schema: bronze_sales
          +tags: ['sales']      # domain tag, additive with ['bronze'] above
    silver:
      +schema: silver
      +materialized: view
      +tags: ['silver']
      ads:
        +materialized: incremental
        +incremental_strategy: merge
        +tags: ['ads']
    gold:
      +schema: gold
      +materialized: table
      +tags: ['gold']
```

Two things to read off it:

- **Tags are additive down the hierarchy**, so a model in
  `bronze/staging/sales/` carries both `bronze` and `sales`. That is what makes
  `--select tag:sales` cut across layers while `tag:bronze` cuts across domains.
- **The only `+materialized` override is `ads`**, promoted from the silver `view`
  default to `incremental`. Everything else inherits.

Prefer path-level settings so a reviewer can reason about behavior from the tree alone.
Scattered inline `{{ config(...) }}` blocks are a maintenance smell — reach for one only
when a single model genuinely differs from its siblings, and say why in a comment. The
legitimate uses in this project are the `unique_key` on each ADS model, which is
per-model by nature.

## Checklist

- [ ] Config block (or intent comment) is the first thing in the file, followed by a blank line.
- [ ] CTEs read top-to-bottom in dependency order and each major block has a comment.
- [ ] Exactly one `final` CTE and one closing select.
- [ ] Keywords, functions and types are lowercase; `sqlfluff lint` passes.
- [ ] No `select *` except the closing line and import CTEs; every column is named.
- [ ] No pass-through column is re-cast; only literals, derived columns and commented type changes.
- [ ] Every `ref()`/`source()` is aliased once, in `snake_case`, with explicit `as`.
- [ ] Repeated expressions were extracted to a macro or replaced with `dbt_utils`.
- [ ] No hardcoded environment values — `var()` / `env_var()` instead.
- [ ] Incremental models filter with `is_incremental()` so runs touch only new data.
