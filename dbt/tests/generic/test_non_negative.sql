{#-
    Generic test: the column holds no negative values.

    Reusable counterpart to the one-off checks in tests/*.sql. A generic test is
    the right shape whenever the same assertion applies to more than one column:
    it is declared in YAML next to the column it guards, so the test travels with
    the documentation instead of living in a separate file that has to name the
    model itself.

    Nulls PASS. `where column < 0` never matches null, and that is deliberate -
    "is this column populated" is not_null's job, and folding two assertions into
    one test makes a failure ambiguous. Pair with not_null where the column is
    also mandatory.

    Usage (in a model's _models.yml):
        columns:
          - name: unit_price
            tests:
              - non_negative

    With a tolerance, for a column where small negatives are legitimate noise
    (e.g. a rounding artefact in a derived amount):
        columns:
          - name: net_sales_amount
            tests:
              - non_negative:
                  arguments:
                    tolerance: 0.01
-#}
{% test non_negative(model, column_name, tolerance=0) %}

select
    {{ column_name }} as offending_value
from {{ model }}
where {{ column_name }} < -1 * {{ tolerance }}

{% endtest %}
