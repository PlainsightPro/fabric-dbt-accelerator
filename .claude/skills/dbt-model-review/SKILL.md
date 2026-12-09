---
name: dbt-model-review
description: >
  Use when reviewing a dbt pull request or auditing existing dbt models against
  Plainsight standards — runs a single pass over structure, SQL style, testing,
  documentation, and orchestration impact, and reports findings by severity.
  Invoke with /dbt-model-review. Use this for reviewing; use the individual
  dbt-* skills when authoring.
---

# dbt Model Review

Review the changed dbt files against Plainsight's standards. Load the detailed rules from
the sibling skills as needed: `dbt-project-structure`, `dbt-column-conventions`,
`dbt-sql-style`, `dbt-testing`, `dbt-documentation`, `dbt-run-and-selectors`.

## Scope the review

```sh
git diff --name-only origin/main...HEAD -- '*.sql' '*.yml'
```

Review only the changed files plus anything the change breaks (renamed models, changed
grain, altered tags). If the diff renames or removes a model, check inbound `ref()` calls,
exposure `depends_on`, and `selectors.yml` before anything else.

## Review passes

**1. Placement & naming**
- Is the model in the layer its content justifies? Staging that joins, or Gold that
  re-derives ADS logic, is misplaced.
- Does the filename match the layer pattern (`stg_`, `int_`, `ads_`, `lnd_`, or a bare
  business name in Gold)?
- Is materialization inherited from `dbt_project.yml` rather than an inline override?

**2. SQL body**
- Config block first, blank line, then CTEs in dependency order with block comments.
- One `final` CTE, one closing select. No `select *` outside import CTEs and that closing line.
- Explicit column lists, lowercase keywords, `snake_case` aliases with explicit `as`.
- Repeated expressions extracted into a macro or replaced with `dbt_utils`.
- No hardcoded dates/environments — `var()` / `env_var()`.
- Incremental models have a working `is_incremental()` filter, with a lookback window if
  source rows change after creation.

**2b. Columns, types and casting**
- Key columns are prefixed `sk_` (own identity), `fk_` (reference) or `dk_` (durable
  natural key); non-key columns are not. `sk_` values come from `surrogate_key_bigint()`.
- Facts use `coalesce(fk_..., 0)` so no key is null.
- A model written against the old `_pk`/`_key` suffixes is a finding only if it is **new**.
  Existing models are unmigrated by design — see `dbt-column-conventions`.
- **No pass-through column is re-cast.** A cast outside bronze needs to be a literal, a
  derived column, or a commented deliberate type change — otherwise it is hiding drift.
- `source_loaded_at` and `dbt_batch_id` are carried through, not recomputed.
- Gold: `data_type` on every column, and no cast in the SQL for a type the contract declares.
- New gold dimension has its unknown member (key `0`, `'Unknown'`, rest null).

**3. Tests**
- Bronze staging: key `not_null` + `unique`, `accepted_values` on enums, source `freshness`.
- ADS/Gold: key uniqueness, `relationships` between facts and dimensions, contracts.
- A unit test accompanies any new `case`/`coalesce`/window edge case, and any bug fix.
- No redundant tests: nothing restating a contract's type, no `not_null` on a
  by-design-nullable column, no third copy of a grain test.
- Watch for tests that were **weakened or deleted** to make CI pass — that's a finding, not a fix.

**4. Documentation**
- Description covers purpose, grain, and refresh expectation.
- Every new column has a business-meaning description; PII/SPI flagged.
- Owner/team set. Repeated business terms use `doc()` rather than copy-paste.
- New downstream consumers have an exposure with `url`, `owner`, `maturity`, `depends_on`.

**5. Orchestration impact**
- Did a tag, exposure name, or selector name change? Those are contracts referenced by
  scheduled jobs — flag any rename.
- Does a new model need to join an existing cadence tag, or will it silently never run?
- Could this change blow up cost — a new full-refresh table where incremental was intended,
  or a heavy `COUNT DISTINCT` in a frequently-built model?

## Reporting

Report findings ranked most severe first, each with file, line, and the concrete failure:

| Severity | Meaning |
|---|---|
| **Critical** | Will produce wrong data, break a scheduled job, or expose PII |
| **Warning** | Silent quality or cost degradation — missing tests, weakened assertions, undocumented columns |
| **Info** | Style and consistency — naming, CTE structure, DRY opportunities |

State what's wrong and what the fix is. Don't restate rules the code already follows, and
don't pad the list — a clean model should get a short report saying so.

## Final gate

- [ ] `dbt build --select state:modified+` is green.
- [ ] `sqlfluff lint` on the changed models passes.
- [ ] `dbt-bouncer --only manifest_checks` passes, with no new `warn`-level violations.
- [ ] `dbt docs generate` introduces no undocumented items.
