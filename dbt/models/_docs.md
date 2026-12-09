{#
    Shared doc blocks: canonical text for columns and concepts that repeat across
    layers. Referenced from the _models.yml files as {{ doc('<name>') }}.

    A block belongs here when the SAME definition appears on more than one model.
    One-off column descriptions stay inline in the model's own YAML - a doc block
    for a single caller just adds a lookup.

    Block names are references: renaming one breaks every doc() call that uses it.
#}

{% docs dbt_batch_id %}
The `invocation_id` of the dbt run that first ingested this row in bronze.

Stamped once by `audit_column()` in the bronze staging layer and carried through
silver and gold unchanged, so a row in a gold mart still names the run that
brought it in. It answers *which run produced this row* — not when the table was
last rebuilt.

Join it to `meta.fct_dbt_runs.invocation_id` to recover that run's start time,
target and dbt command. The run log is only written on the `accept` and `prod`
targets (see `dbt_run_log_targets` in `dbt_project.yml`), so the join resolves
there and not in dev or CI.

Null on a synthetic row that no dbt run ingested, such as a dimension's unknown
member.
{% enddocs %}


{% docs source_loaded_at %}
The timestamp at which the ingestion process wrote this row into the source
lakehouse, read from the source's `_loaded_at` column.

It answers *how fresh is the data*, and is the column source freshness
thresholds are measured against. Carried from bronze to gold unchanged and never
recomputed: once a model drops it or replaces it with a local timestamp, the
answer cannot be recovered.

Read it alongside [dbt_batch_id](#!/docs/dbt_batch_id) when diagnosing stale
figures. A table rebuilt this morning from a feed that stopped last week has a
recent run but an old `source_loaded_at`, and that gap is what distinguishes
"the pipeline broke" from "the feed broke".
{% enddocs %}


{% docs unknown_member %}
Dimensions carry one synthetic row, the *unknown member*, so a fact whose
business key is missing or unmatched is still countable rather than silently
dropped from a join.

It has surrogate key `0`, `'UNKNOWN'` as its natural key, `'Unknown'` in text
attributes, and null everywhere else — null rather than a dummy number or date,
so the row cannot skew a sum or stretch a date axis in a report.

Facts resolve an unmatched key to `0` instead of leaving it null, because a null
foreign key in Power BI lands in a hidden blank row that changes totals without
appearing on the page.
{% enddocs %}
