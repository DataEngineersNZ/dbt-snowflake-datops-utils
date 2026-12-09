{#
  Helper macros for clean_functions / has_matching_nodes.
#}


{# ── _clean_scope_nodes_to_current_project ──
   Optionally restricts a list of graph nodes to only those defined in the current/root dbt
   project (node.package_name == project_name), excluding nodes compiled from installed packages
   (dependencies). When current_project_only is false (the default used by all clean_* macros),
   nodes are returned unfiltered, so any package-defined model/seed/snapshot still protects a
   matching Snowflake object from cleanup -- this preserves pre-existing behavior.
   When current_project_only is true, objects that exist in the database solely because an
   installed package materializes a model with that name are treated as orphaned, just like any
   other unmanaged object. #}
{% macro _clean_scope_nodes_to_current_project(nodes, current_project_only=False) %}
    {% if current_project_only %}
        {{ return(nodes | selectattr("package_name", "equalto", project_name) | list) }}
    {% else %}
        {{ return(nodes) }}
    {% endif %}
{% endmacro %}


{# ── collapse_whitespace ──
   Replace all runs of whitespace (spaces, tabs, newlines) with a single space and trim.
   Python's str.split() with no args splits on any whitespace and discards empties,
   so joining the result reliably collapses arbitrary whitespace runs. #}
{% macro collapse_whitespace(value) %}
    {{ return(value.split() | join(' ')) }}
{% endmacro %}


{# ── split_params ──
   Split a parameter string by commas, respecting parentheses.
   e.g. "p_id NUMBER(3, 0), p_name VARCHAR" -> ["p_id NUMBER(3, 0)", "p_name VARCHAR"]
   Plain comma-split would incorrectly break inside NUMBER(3, 0). #}
{% macro split_params(params_str) %}
    {% set result = [] %}
    {% set ns = namespace(current='', depth=0) %}
    {% for char in params_str %}
        {% if char == '(' %}
            {% set ns.depth = ns.depth + 1 %}
            {% set ns.current = ns.current ~ char %}
        {% elif char == ')' %}
            {% set ns.depth = ns.depth - 1 %}
            {% set ns.current = ns.current ~ char %}
        {% elif char == ',' and ns.depth == 0 %}
            {% do result.append(ns.current | trim) %}
            {% set ns.current = '' %}
        {% else %}
            {% set ns.current = ns.current ~ char %}
        {% endif %}
    {% endfor %}
    {# Append the last parameter #}
    {% if ns.current | trim | length > 0 %}
        {% do result.append(ns.current | trim) %}
    {% endif %}
    {{ return(result) }}
{% endmacro %}


{# ── normalize_param_type ──
   Snowflake elides a NUMBER-family parameter's precision/scale from
   information_schema.{functions,procedures}.argument_signature when it is
   the default (38, 0) -- a parameter declared NUMBER(38,0), the
   single-argument form NUMBER(38) (scale implied 0), or the bare alias
   NUMBER/DECIMAL/NUMERIC (DECIMAL and NUMERIC are synonyms for NUMBER(38,0)
   when no precision is given at all) is reported back as bare NUMBER, not
   the form it was declared with. Without normalizing this, a dbt config
   that explicitly writes out the default precision (e.g. copied from a
   DESCRIBE/GET_DDL output) never matches the live Snowflake signature, and
   clean_functions treats the object as orphaned and drops it on every
   single run even though nothing actually changed.

   Internal whitespace (e.g. "NUMBER( 38 , 0 )") is stripped entirely before
   checking for one of these default forms, so spacing variations don't
   cause a false mismatch either. Collapse any of them to bare "number"
   before comparing; every other type (including a genuinely different
   NUMBER precision/scale such as NUMBER(15, 2)) is returned unchanged
   (lowercased and trimmed only, whitespace preserved). #}
{% macro normalize_param_type(type_str) %}
    {%- set normalized = (type_str | default('', true)) | lower | trim -%}
    {%- set compact = normalized | replace(' ', '') -%}
    {%- set default_numeric_bases = ['number', 'decimal', 'numeric'] -%}
    {%- set is_default_precision = false -%}
    {%- for base in default_numeric_bases -%}
        {%- if compact in [base, base ~ '(38)', base ~ '(38,0)'] -%}
            {%- set is_default_precision = true -%}
        {%- endif -%}
    {%- endfor -%}
    {%- if is_default_precision -%}
        {{ return('number') }}
    {%- else -%}
        {{ return(normalized) }}
    {%- endif -%}
{% endmacro %}


{# ── extract_param_type ──
   Given a single parameter string such as:
     "target_timezone varchar default 'Pacific/Auckland'"
     "p_amount number(15, 2) default 0"
     "varchar"                         (type-only, no name)
     "number(3, 0)"                    (type-only with precision)
   Return just the type portion, e.g. "varchar", "number(15, 2)", "number(3, 0)".

   Strategy:
     1. Collapse whitespace so tokens are cleanly separated.
     2. If only one token -> it IS the type (Snowflake type-only format).
     3. If two or more -> first token is the param name.
        Everything from the second token up to (but not including) "default" is the type.
   This handles multi-word / parenthesised types correctly.

   The extracted type is passed through normalize_param_type before being
   returned, so callers always get a comparison-ready value and don't need
   to remember to normalize it themselves. #}
{% macro extract_param_type(param_str) %}
    {% set cleaned = dbt_dataengineers_utils.collapse_whitespace(param_str) %}
    {% set parts = cleaned.split(' ') %}

    {% if parts | length == 0 or (parts | length == 1 and parts[0] | length == 0) %}
        {{ return('') }}
    {% elif parts | length == 1 %}
        {# Type-only (no param name) #}
        {{ return(dbt_dataengineers_utils.normalize_param_type(parts[0])) }}
    {% else %}
        {# If the first token contains '(' it is a type with precision (e.g. "number(15, 2)")
           not a param name, so reassemble all tokens as the type. #}
        {% if '(' in parts[0] %}
            {% set type_parts = [] %}
            {% for token in parts %}
                {% if token | lower == 'default' %}
                    {{ return(dbt_dataengineers_utils.normalize_param_type(type_parts | join(' '))) }}
                {% else %}
                    {% do type_parts.append(token) %}
                {% endif %}
            {% endfor %}
            {{ return(dbt_dataengineers_utils.normalize_param_type(type_parts | join(' '))) }}
        {% else %}
            {# First token is the param name; collect type tokens until we hit "default" #}
            {% set type_parts = [] %}
            {% for token in parts[1:] %}
                {% if token | lower == 'default' %}
                    {{ return(dbt_dataengineers_utils.normalize_param_type(type_parts | join(' '))) }}
                {% else %}
                    {% do type_parts.append(token) %}
                {% endif %}
            {% endfor %}
            {{ return(dbt_dataengineers_utils.normalize_param_type(type_parts | join(' '))) }}
        {% endif %}
    {% endif %}
{% endmacro %}
