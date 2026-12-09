---
name: dbt-tooling-setup
description: >
  Use when setting up or troubleshooting dbt tooling — onboarding a developer,
  configuring SQLFluff with the dbt templater, VS Code extensions like dbt Power
  User, choosing and pinning community packages in packages.yml (dbt-utils,
  dbt-codegen, dbt_project_evaluator, dbt_expectations, elementary), or
  evaluating optional AI tooling such as dbt Wizard.
---

# dbt Tooling & Onboarding

Source of truth: [`docs/technical-guidelines/dbt/third-party-tooling.md`](../../../docs/technical-guidelines/dbt/third-party-tooling.md)

The two tools that matter most: **dbt Power User** in VS Code, paired with **SQLFluff**
linting configured for dbt templating. Everything else is optional.

## Onboarding a developer

Install from the pinned requirements file — never `pip install dbt-<adapter>` ad
hoc. The adapter and the linters gate the build, so everyone and every pipeline
runs the same versions:

```sh
pip install -r requirements/requirements.txt
pre-commit install            # fast offline hooks; see .pre-commit-config.yaml
```

```sh
cd dbt
dbt parse --target ci                                      # fastest validity check
sqlfluff lint --config .sqlfluff-ci models tests           # before opening a PR
dbt-bouncer --config-file dbt-bouncer.yml --only manifest_checks
```

`requirements/requirements-setup.txt` is separate and only needed for one-time
provisioning (`terraform apply`) — not for day-to-day work.

Set `DBT_PROFILES_DIR` to the `dbt/` directory, and export the connection
variables before running anything: the `_sources.yml` files read
`DBT_FABRIC_SOURCE_DATABASE` as a bare `env_var()` with no default, so **`dbt
parse` fails outright when it is unset**.

```sh
set -a; . ./.env; set +a
```

Recommend editor extensions via `.vscode/extensions.json` so a new clone
suggests them automatically:

```json
{
  "recommendations": [
    "innoverio.vscode-dbt-power-user",
    "ms-python.python",
    "ms-mssql.mssql"
  ]
}
```

## dbt Power User

Primary VS Code extension for dbt navigation and documentation.

- Graph and lineage browsing from manifest artifacts — point it at `target/manifest.json`
  for accurate lineage.
- `ref()`/`source()` auto-complete and quick-open of dependent models.
- Inline editing of model/column descriptions, which is the fastest way to drive down
  undocumented items.
- Enable **Generate Documentation Stub** so `_models.yml` stays synchronized as models
  are added.

## SQLFluff

Enforces consistent SQL/Jinja style and catches templating errors before CI does.

The config lives in **`dbt/.sqlfluff-ci`** and must be passed explicitly — there
is no plain `.sqlfluff`, so a bare `sqlfluff lint models` silently falls back to
the `ansi` dialect and reports errors that aren't real:

```ini
[sqlfluff]
dialect = tsql
templater = dbt
max_line_length = 120
exclude_rules = L009

[sqlfluff:templater:dbt]
project_dir = .
profiles_dir = .
target = ci

[sqlfluff:rules:capitalisation.keywords]
capitalisation_policy = lower
```

```sh
cd dbt
sqlfluff lint --config .sqlfluff-ci models tests
sqlfluff fix  --config .sqlfluff-ci models     # always review the diff
```

- `dialect = tsql` is the Fabric Warehouse dialect. Set it to your actual
  warehouse (`databricks`, `snowflake`, …) on other projects — never leave `ansi`.
- `templater = dbt` is what makes it Jinja-aware; without it every `{{ ref() }}`
  is a parse error.
- **It needs a live connection.** The dbt templater compiles through dbt, and the
  incremental silver models resolve `is_incremental()` against the warehouse, so
  `target = ci` authenticates with the service principal. This is why linting is
  a CI job and not a pre-commit hook.

## Community packages

> **This project currently has no `packages.yml` and no dbt packages at all.**
> The section below is the standard to follow *when one is added* — it is not a
> description of the project today. Two consequences worth knowing:
>
> - `dbt_utils` was deliberately removed. It was the only dependency, and
>   `packages.yml` floated its version range, so a release that changed macro
>   behaviour could have silently rotated every surrogate key in the warehouse.
>   `macros/surrogate_key_bigint.sql` documents the full reasoning. **Do not
>   reintroduce it to save a few lines** — raise it as a decision first.
> - The `dbt deps` step in both CI pipelines is therefore a no-op today. It is
>   kept so that adding a package needs no pipeline change.

Use a **small, pinned** set. Evaluate maintenance, adapter support, and performance before
adopting anything new.

| Package | Why use it | Guardrails |
|---|---|---|
| `dbt-utils` | Canonical macros and reusable tests | Default include; pin the version |
| `dbt-codegen` | Generate YAML/model stubs to accelerate docs | Review generated code; don't commit unedited |
| `dbt_project_evaluator` | Governance checks for structure/tests | **Weigh against `dbt-bouncer` first — see below.** Run in CI on a schedule; validate findings before blocking |
| `audit_helper` | Lightweight reconciliation patterns | Scope to critical flows; keep configs adapter-agnostic |
| `dbt_expectations` | Rich expectations-style tests | Powerful but slow on large tables; sample or partition |
| `elementary` | Monitoring/observability for dbt runs | Adds overhead; justify for teams needing run-time telemetry |

`dbt-bouncer` is not in that table because it is not a dbt package — it is a
standalone CLI and it is this project's **convention gate**. See below.

## Enforce your conventions mechanically

A convention that lives only in a skill or a review checklist drifts. Every rule
that can be checked against `manifest.json` should be, as a CI step, so a
violation fails a PR instead of waiting for a reviewer to notice.

That is `dbt-bouncer`'s job here. It reads artifacts only — **no warehouse
connection** — so it runs straight after `dbt parse`, in seconds, before
anything is built:

```sh
dbt parse
dbt-bouncer --config-file dbt-bouncer.yml --only manifest_checks
```

The config pattern that makes this adoptable on an existing project:

```yaml
# default everything to warn, so existing gaps don't block work
severity: warn

manifest_checks:
  # ...but promote to error anything already 100% compliant,
  # so compliance can only ever ratchet forward
  - name: check_model_names
    include: ^models/bronze/staging
    model_name_pattern: ^stg_[a-z0-9]+__[a-z0-9_]+$
    severity: error
  - name: check_model_description_populated
    severity: error
  - name: check_model_has_meta_keys
    include: ^models/(silver|gold)
    keys: [owner]
    severity: error

  # known gaps: visible, not blocking
  - name: check_model_has_unique_test
```

**`severity: warn` as the default with compliant checks promoted to `error` is
the whole trick.** A gate that fails on day one gets switched off; a gate that
locks in what you already do, and reports the rest, survives. When a warn-level
gap reaches full coverage, promote it and it can never regress.

What is worth gating: naming patterns per layer, description coverage, required
`meta` keys (`owner`, `grain`), key uniqueness tests, orphaned sources, and the
layer rules — a bronze model that `ref()`s another model, a silver or gold model
reading a `source()` directly, a source read by more than one staging model.

Record *why* a check sits at `warn` next to it, and keep the known gaps in a
tracked document rather than in someone's memory.

### `dbt-bouncer` or `dbt_project_evaluator`?

Both check project conventions. They differ in *where the findings live*, and
that is the whole decision.

| | `dbt-bouncer` | `dbt_project_evaluator` |
|---|---|---|
| Findings are | CLI exit code + log | ~30 dbt models materialized **into your warehouse** |
| Needs a warehouse connection | No — reads `manifest.json` | Yes, it builds and tests models |
| Runs | After `dbt parse`, in seconds | As part of a build |
| In your DAG and docs | No | Yes |
| Conventions it knows | Whatever you configure | dbt Labs' generic `staging`/`intermediate`/`marts` shape |

**Default to `dbt-bouncer`.** On a project of this size its ~30 relations would
outnumber the models they govern, they land in your lineage graph and your
`dbt docs`, they add build time to every run, and its naming opinions flag our
`ads_` prefix and `__` separator as violations until reconfigured. You get the
same class of check for none of that.

`dbt_project_evaluator` earns its cost when you specifically want governance
findings as **queryable, trendable data** — coverage over time, a dashboard,
different teams owning different violation types — on a project large enough that
30 extra relations are noise rather than a third of the warehouse.

**So if you are reaching for `dbt_project_evaluator` and do not want 30 models in
your warehouse for governance checks, the answer is `dbt-bouncer`.** Don't run
both: you get two tools reporting overlapping findings, one of them polluting the
schema the other reads.

```yaml
# packages.yml — never float a version
packages:
  - package: dbt-labs/dbt_utils
    version: 1.1.1
```

Review package upgrades alongside dbt-core minor releases.

## Optional tooling

**dbt VS Code Extension (Fusion Engine preview)** — experimental Fusion Engine completion
and semantic cues. An add-on alongside dbt Power User for teams wanting graph-aware hints.
Keep lint and tests as the source of truth, disable conflicting shortcuts, and validate
features per adapter.

**dbt Wizard (AI agent)** — an AI dev agent purpose-built for dbt. Unlike general-purpose
coding agents, it's grounded in a native metadata engine (lineage, model health, tests,
contracts, run results, semantic definitions) rather than just reading files, so it
understands how a project connects before changing anything.

- Checks upstream/downstream dependencies before changing code, then compiles and builds
  changes before surfacing them. Approval mode shows every change as a diff first.
- Fits building (models + tests/docs/semantic definitions), lineage-aware debugging, and
  migrations (updates every `ref`, test, and YAML config with a reviewable diff).
- Surfaces: terminal CLI (`wizard` on PATH, works with dbt Core or Fusion) or a chat-first
  workspace in Studio IDE.
- **Licensing guardrail:** bring-your-own-key requires a direct Anthropic API key —
  Anthropic enterprise/subscription plans (e.g. Claude Enterprise) are not supported. A
  ChatGPT subscription can be connected. *(Accurate as of July 2026 — re-verify.)*
- Treat as optional and evaluate before adopting, same as the Fusion Engine preview.

## Checklist

- [ ] Dependencies came from `requirements/requirements.txt`, not an ad-hoc `pip install`.
- [ ] If a `packages.yml` was added, every package in it has an exact pinned version.
- [ ] `pre-commit install` has been run; the automatic hooks pass offline.
- [ ] `dbt-bouncer` runs in CI after `dbt parse`, and any check now at 100%
      coverage has been promoted from `warn` to `error`.
- [ ] `.sqlfluff-ci` sets `dialect = tsql` and `templater = dbt`, and lint is
      invoked with `--config .sqlfluff-ci`.
- [ ] `sqlfluff lint --config .sqlfluff-ci models tests` passes before the PR.
- [ ] `DBT_PROFILES_DIR` and the `DBT_FABRIC_*` variables are exported, and no
      credentials are committed.
