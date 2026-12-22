"""
    query(client, sql; params=nothing, format=:json, timeout_ms=10_000,
          max_results=nothing, poll_timeout=600.0) -> Vector{NamedTuple} | Arrow.Table

Execute a SQL query against BigQuery and return the full result set.

* `params`: query parameters — pass a `Dict` for named parameters
  (referenced as `@name` in SQL) or a `Vector` for positional ones
  (referenced as `?`). Prefer parameters over string interpolation to
  avoid SQL injection. `DateTime` parameters are sent as `TIMESTAMP` and
  **interpreted as UTC**; pass DATETIME values as `String`s instead.
  See the `_bq_param_type` docstring for the type mapping.
* `format=:json` (default): parse rows from the REST API response into
  `Vector{NamedTuple}`. Works for all result sizes supported by `jobs.query`.
* `format=:columnar`: parse pages directly into a `NamedTuple` of typed column
  `Vector`s (a `Tables.jl` column table), avoiding per-row `NamedTuple` boxing
  and significantly reducing memory and CPU overhead on large result sets.
* `format=:arrow`: parse directly into typed columns and convert to
  `Arrow.Table` client-side without materializing intermediate row `NamedTuple`s.
* `timeout_ms`: server-side wait passed to `jobs.query` (`timeoutMs`).
* `poll_timeout`: client-side deadline in seconds for the whole job to
  complete. Throws `GoogleApiCore.TimeoutError` when exceeded.

```julia
query(bq, "SELECT name FROM t WHERE age > @min_age AND city = @city";
      params=Dict("min_age" => 20, "city" => "Tokyo"))
query(bq, "SELECT ? + ?"; params=[1, 2])
```

Column values are converted to Julia types — `INT64 → Int64`,
`FLOAT64 → Float64`, `BOOL → Bool`, `TIMESTAMP/DATETIME → Dates.DateTime`
(TIMESTAMP is UTC; both truncate to millisecond precision),
`DATE → Dates.Date`, `TIME → Dates.Time`, `BYTES → Vector{UInt8}`,
`RECORD/STRUCT →` nested `NamedTuple`, `REPEATED →` `Vector`. `NUMERIC` and
`BIGNUMERIC` are kept as lossless `String`s (parse explicitly if you can
tolerate `Float64` rounding); SQL `NULL` becomes `missing`. See the
`_coerce_value` docstring for the full table.

Note: true zero-copy Arrow streaming requires the BigQuery Storage Read API
(gRPC). That is not implemented in v0.1. See the project issue tracker for
the `GoogleBigQueryStorage.jl` roadmap item.

Pages are followed automatically via `jobs.getQueryResults`.
"""
function query(client::BQClient, sql::AbstractString;
               params::Union{AbstractDict, AbstractVector, Nothing}=nothing,
               format::Symbol=:json,
               timeout_ms::Int=10_000,
               max_results::Union{Int, Nothing}=nothing,
               poll_timeout::Real=600.0)
    format in (:arrow, :columnar, :json) ||
        throw(ArgumentError("format must be :arrow, :columnar, or :json"))

    body = Dict{String, Any}(
        "query" => sql,
        "useLegacySql" => false,
        "timeoutMs" => timeout_ms,
        "location" => client.location,
    )
    if max_results !== nothing
        body["maxResults"] = max_results
    end
    if params !== nothing
        mode, qp = _build_query_parameters(params)
        body["parameterMode"]   = mode
        body["queryParameters"] = qp
    end
    encoded = JSON.json(body)

    path = "bigquery/v2/projects/$(client.project_id)/queries"
    resp = _bq_request(client, "POST", path; body=encoded, content_type="application/json")
    initial = JSON.parse(IOBuffer(resp.body))

    job_ref = initial["jobReference"]
    job_id = String(job_ref["jobId"])
    location = haskey(job_ref, "location") ? String(job_ref["location"]) : nothing

    deadline = time() + Float64(poll_timeout)
    if format == :columnar || format == :arrow
        cols = _collect_columns(client, initial, job_id, location, max_results,
                                deadline, Float64(poll_timeout))
        return format == :arrow ? _columns_to_arrow(cols) : cols
    end
    return _collect_json(client, initial, job_id, location, max_results, deadline,
                         Float64(poll_timeout))
end

function _get_results_page(client::BQClient, job_id::AbstractString,
                           page_token::Union{AbstractString, Nothing},
                           location::Union{AbstractString, Nothing};
                           max_results::Union{Int, Nothing}=nothing)
    q = Dict{String, Any}()
    if page_token !== nothing && !isempty(page_token)
        q["pageToken"] = page_token
    end
    if location !== nothing
        q["location"] = location
    end
    if max_results !== nothing
        q["maxResults"] = max_results
    end
    path = "bigquery/v2/projects/$(client.project_id)/queries/$(job_id)"
    resp = _bq_request(client, "GET", path; query=q)
    return JSON.parse(IOBuffer(resp.body))
end


function _collect_columns(client::BQClient, first_page, job_id, location, max_results,
                          deadline::Float64, poll_timeout::Float64)
    page = first_page
    poll_interval = 0.2
    names = nothing
    parsers = nothing
    cols = nothing
    while true
        if !get(page, "jobComplete", true)
            if time() >= deadline
                throw(GoogleApiCore.TimeoutError(
                    "BigQuery job $(job_id) did not complete", poll_timeout))
            end
            sleep(poll_interval)
            poll_interval = min(poll_interval * 1.5, 5.0)
            page = _get_results_page(client, job_id, nothing, location; max_results=max_results)
            continue
        end
        if cols === nothing
            schema_fields = _parse_schema(page)
            names   = Tuple(f.name for f in schema_fields)
            parsers = [_column_parser(f) for f in schema_fields]
            cols    = AbstractVector[_make_column_vector(f) for f in schema_fields]
        end
        rows = get(page, "rows", nothing)
        if rows !== nothing
            _append_rows_to_columns!(cols, parsers, rows)
        end
        token = get(page, "pageToken", nothing)
        if token === nothing || isempty(token)
            break
        end
        page = _get_results_page(client, job_id, token, location; max_results=max_results)
    end
    cols === nothing && return NamedTuple()
    return NamedTuple{names}(Tuple(cols))
end

function _collect_json(client::BQClient, first_page, job_id, location, max_results,
                       deadline::Float64, poll_timeout::Float64)
    out = NamedTuple[]
    page = first_page
    poll_interval = 0.2
    # The schema is only present once the job is complete, so it must be
    # parsed from the first *complete* page (the initial jobs.query response
    # carries no schema when jobComplete=false).
    names = nothing
    parsers = nothing
    while true
        if !get(page, "jobComplete", true)
            if time() >= deadline
                throw(GoogleApiCore.TimeoutError(
                    "BigQuery job $(job_id) did not complete", poll_timeout))
            end
            sleep(poll_interval)
            poll_interval = min(poll_interval * 1.5, 5.0)
            page = _get_results_page(client, job_id, nothing, location; max_results=max_results)
            continue
        end
        if parsers === nothing
            schema_fields = _parse_schema(page)
            names   = Tuple(f.name for f in schema_fields)
            parsers = [_column_parser(f) for f in schema_fields]
        end
        rows = get(page, "rows", nothing)
        if rows !== nothing
            sizehint!(out, length(out) + length(rows))
            for row in rows
                push!(out, _row_to_namedtuple_compiled(row, names, parsers))
            end
        end
        token = get(page, "pageToken", nothing)
        if token === nothing || isempty(token)
            break
        end
        page = _get_results_page(client, job_id, token, location; max_results=max_results)
    end
    return out
end

function _parse_schema(page)
    schema = get(page, "schema", nothing)
    schema === nothing && return BQField[]
    return _parse_schema_fields(schema["fields"])
end

function _parse_schema_fields(fields)
    return [BQField(Symbol(f["name"]),
                    uppercase(String(f["type"])),
                    String(get(f, "mode", "NULLABLE")),
                    haskey(f, "fields") ? _parse_schema_fields(f["fields"]) : BQField[])
            for f in fields]
end
