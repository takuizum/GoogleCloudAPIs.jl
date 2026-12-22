"""
    BQJob

Summary metadata for a BigQuery job (query or load).

Fields:
- `job_id::String`
- `location::Union{String, Nothing}`
- `state::String` — e.g. `"PENDING"`, `"RUNNING"`, `"DONE"`
- `total_bytes_processed::Union{Int64, Nothing}`
- `total_bytes_billed::Union{Int64, Nothing}`
- `cache_hit::Bool`
"""
struct BQJob
    job_id::String
    location::Union{String, Nothing}
    state::String
    total_bytes_processed::Union{Int64, Nothing}
    total_bytes_billed::Union{Int64, Nothing}
    cache_hit::Bool
end

function _parse_bq_job(doc::AbstractDict)
    ref = get(doc, "jobReference", Dict{String, Any}())
    job_id = String(get(ref, "jobId", ""))
    location = haskey(ref, "location") ? String(ref["location"]) : nothing
    status = get(doc, "status", Dict{String, Any}())
    state = String(get(status, "state", "UNKNOWN"))
    stats = get(doc, "statistics", Dict{String, Any}())
    qstats = get(stats, "query", Dict{String, Any}())

    tbp_raw = get(stats, "totalBytesProcessed", get(qstats, "totalBytesProcessed", nothing))
    tbp = tbp_raw === nothing ? nothing : parse(Int64, String(string(tbp_raw)))

    tbb_raw = get(qstats, "totalBytesBilled", nothing)
    tbb = tbb_raw === nothing ? nothing : parse(Int64, String(string(tbb_raw)))

    cache_hit = Bool(get(qstats, "cacheHit", false))
    return BQJob(job_id, location, state, tbp, tbb, cache_hit)
end

function _check_job_error(doc::AbstractDict, job_id::AbstractString)
    status = get(doc, "status", nothing)
    status isa AbstractDict || return nothing
    err = get(status, "errorResult", nothing)
    err isa AbstractDict || return nothing
    msg = string(get(err, "message", "BigQuery job failed"))
    reason = string(get(err, "reason", ""))
    detail = isempty(reason) ? msg : "$(reason): $(msg)"
    throw(GoogleApiCore.GoogleAPIError(400, "Job $(job_id) failed — $(detail)"))
end

"""
    get_job(client, job_id; location=client.location) -> BQJob

Fetch the current status and statistics of a BigQuery job.
"""
function get_job(client::BQClient, job_id::AbstractString;
                 location::Union{AbstractString, Nothing}=client.location)
    q = Dict{String, Any}()
    if location !== nothing && !isempty(location)
        q["location"] = String(location)
    end
    path = "bigquery/v2/projects/$(client.project_id)/jobs/$(job_id)"
    resp = _bq_request(client, "GET", path; query=q)
    return _parse_bq_job(JSON.parse(IOBuffer(resp.body)))
end

function _wait_for_job(client::BQClient, job_id::AbstractString,
                       location::Union{AbstractString, Nothing},
                       poll_timeout::Real)
    deadline = time() + Float64(poll_timeout)
    poll_interval = 0.2
    path = "bigquery/v2/projects/$(client.project_id)/jobs/$(job_id)"
    q = Dict{String, Any}()
    if location !== nothing && !isempty(location)
        q["location"] = String(location)
    end
    while true
        resp = _bq_request(client, "GET", path; query=q)
        doc = JSON.parse(IOBuffer(resp.body))
        status = get(doc, "status", Dict{String, Any}())
        if String(get(status, "state", "")) == "DONE"
            _check_job_error(doc, job_id)
            return _parse_bq_job(doc)
        end
        if time() >= deadline
            throw(GoogleApiCore.TimeoutError(
                "BigQuery job $(job_id) did not complete", Float64(poll_timeout)))
        end
        sleep(poll_interval)
        poll_interval = min(poll_interval * 1.5, 5.0)
    end
end

"""
    dry_run(client, sql; params=nothing) -> BQJob

Validate `sql` and estimate `total_bytes_processed` without executing the query
or incurring charges.
"""
function dry_run(client::BQClient, sql::AbstractString;
                 params::Union{AbstractDict, AbstractVector, Nothing}=nothing)
    qcfg = Dict{String, Any}(
        "query"        => String(sql),
        "useLegacySql" => false,
    )
    if params !== nothing
        mode, qp = _build_query_parameters(params)
        qcfg["parameterMode"]   = mode
        qcfg["queryParameters"] = qp
    end
    payload = Dict{String, Any}(
        "configuration" => Dict{String, Any}(
            "query"  => qcfg,
            "dryRun" => true,
        ),
        "jobReference" => Dict{String, Any}(
            "location" => client.location,
        ),
    )
    path = "bigquery/v2/projects/$(client.project_id)/jobs"
    resp = _bq_request(client, "POST", path;
                       body=JSON.json(payload), content_type="application/json")
    return _parse_bq_job(JSON.parse(IOBuffer(resp.body)))
end

"""
    query(client, sql; params=nothing, format=:json, timeout_ms=10_000,
          max_results=nothing, poll_timeout=600.0,
          maximum_bytes_billed=nothing, destination_table=nothing,
          write_disposition=nothing, create_disposition=nothing) -> Vector{NamedTuple} | Arrow.Table

Execute a SQL query against BigQuery and return the full result set.

* `params`: query parameters — pass a `Dict` for named parameters
  (referenced as `@name` in SQL) or a `Vector` for positional ones
  (referenced as `?`). Prefer parameters over string interpolation to
  avoid SQL injection. `DateTime` parameters are sent as `TIMESTAMP` and
  **interpreted as UTC**; pass DATETIME values as `String`s instead.
  See the `_bq_param_type` docstring for the type mapping.
* `format=:json` (default): parse rows from the REST API response into
  `Vector{NamedTuple}`. Works for all result sizes supported by `jobs.query`.
* `format=:arrow`: same as `:json` but converts the result to `Arrow.Table`
  client-side. Provides a columnar interface without requiring gRPC.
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
               poll_timeout::Real=600.0,
               maximum_bytes_billed::Union{Int, Nothing}=nothing,
               destination_table::Union{Tuple{AbstractString, AbstractString}, Nothing}=nothing,
               write_disposition::Union{AbstractString, Nothing}=nothing,
               create_disposition::Union{AbstractString, Nothing}=nothing)
    format in (:arrow, :json) || throw(ArgumentError("format must be :arrow or :json"))

    if destination_table !== nothing
        ds_id, tbl_id = destination_table
        qcfg = Dict{String, Any}(
            "query" => String(sql),
            "useLegacySql" => false,
            "destinationTable" => Dict{String, Any}(
                "projectId" => client.project_id,
                "datasetId" => String(ds_id),
                "tableId"   => String(tbl_id),
            ),
        )
        maximum_bytes_billed !== nothing && (qcfg["maximumBytesBilled"] = string(maximum_bytes_billed))
        write_disposition    !== nothing && (qcfg["writeDisposition"]   = String(write_disposition))
        create_disposition   !== nothing && (qcfg["createDisposition"]  = String(create_disposition))
        if params !== nothing
            mode, qp = _build_query_parameters(params)
            qcfg["parameterMode"]   = mode
            qcfg["queryParameters"] = qp
        end
        payload = Dict{String, Any}(
            "configuration" => Dict{String, Any}("query" => qcfg),
            "jobReference"  => Dict{String, Any}("location" => client.location),
        )
        path = "bigquery/v2/projects/$(client.project_id)/jobs"
        resp = _bq_request(client, "POST", path;
                           body=JSON.json(payload), content_type="application/json")
        job_doc = JSON.parse(IOBuffer(resp.body))
        job_ref = job_doc["jobReference"]
        job_id = String(job_ref["jobId"])
        loc = haskey(job_ref, "location") ? String(job_ref["location"]) : client.location
        _wait_for_job(client, job_id, loc, poll_timeout)
        first_page = _get_results_page(client, job_id, nothing, loc; max_results=max_results)
        deadline = time() + Float64(poll_timeout)
        rows = _collect_json(client, first_page, job_id, loc, max_results, deadline,
                             Float64(poll_timeout))
        return format == :arrow ? _rows_to_arrow(rows) : rows
    end

    body = Dict{String, Any}(
        "query" => sql,
        "useLegacySql" => false,
        "timeoutMs" => timeout_ms,
        "location" => client.location,
    )
    if max_results !== nothing
        body["maxResults"] = max_results
    end
    if maximum_bytes_billed !== nothing
        body["maximumBytesBilled"] = string(maximum_bytes_billed)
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
    rows = _collect_json(client, initial, job_id, location, max_results, deadline,
                         Float64(poll_timeout))
    format == :arrow ? _rows_to_arrow(rows) : rows
end

"""
    QueryPageIterator

Lazy iterator returned by [`query_pages`](@ref) that yields one page of query
results (`Vector{NamedTuple}`) at a time without buffering the entire result
set in memory.
"""
struct QueryPageIterator
    client::BQClient
    job_id::String
    location::Union{String, Nothing}
    max_results::Union{Int, Nothing}
    schema_fields::Vector{BQField}
    first_page::Dict{String, Any}
end

Base.IteratorSize(::Type{QueryPageIterator}) = Base.SizeUnknown()
Base.IteratorEltype(::Type{QueryPageIterator}) = Base.HasEltype()
Base.eltype(::Type{QueryPageIterator}) = Vector{NamedTuple}

function _parse_page_rows(page::AbstractDict, fields::Vector{BQField})
    rows = get(page, "rows", nothing)
    out = NamedTuple[]
    if rows !== nothing
        sizehint!(out, length(rows))
        for row in rows
            push!(out, _row_to_namedtuple(row, fields))
        end
    end
    return out
end

function Base.iterate(iter::QueryPageIterator)
    page_rows = _parse_page_rows(iter.first_page, iter.schema_fields)
    token = get(iter.first_page, "pageToken", nothing)
    next_tok = (token === nothing || isempty(String(token))) ? nothing : String(token)
    if isempty(page_rows) && next_tok === nothing
        return nothing
    end
    return page_rows, next_tok
end

function Base.iterate(iter::QueryPageIterator, next_tok::Union{String, Nothing})
    next_tok === nothing && return nothing
    page = _get_results_page(iter.client, iter.job_id, next_tok, iter.location;
                             max_results=iter.max_results)
    page_rows = _parse_page_rows(page, iter.schema_fields)
    token = get(page, "pageToken", nothing)
    following = (token === nothing || isempty(String(token))) ? nothing : String(token)
    return page_rows, following
end

"""
    query_pages(client, sql; params=nothing, timeout_ms=10_000,
                max_results=nothing, poll_timeout=600.0,
                maximum_bytes_billed=nothing) -> QueryPageIterator

Execute `sql` and return a lazy iterator yielding one page (`Vector{NamedTuple}`)
per `jobs.getQueryResults` call, allowing large result sets to be processed in
bounded memory.
"""
function query_pages(client::BQClient, sql::AbstractString;
                     params::Union{AbstractDict, AbstractVector, Nothing}=nothing,
                     timeout_ms::Int=10_000,
                     max_results::Union{Int, Nothing}=nothing,
                     poll_timeout::Real=600.0,
                     maximum_bytes_billed::Union{Int, Nothing}=nothing)
    body = Dict{String, Any}(
        "query" => String(sql),
        "useLegacySql" => false,
        "timeoutMs" => timeout_ms,
        "location" => client.location,
    )
    max_results          !== nothing && (body["maxResults"] = max_results)
    maximum_bytes_billed !== nothing && (body["maximumBytesBilled"] = string(maximum_bytes_billed))
    if params !== nothing
        mode, qp = _build_query_parameters(params)
        body["parameterMode"]   = mode
        body["queryParameters"] = qp
    end
    path = "bigquery/v2/projects/$(client.project_id)/queries"
    resp = _bq_request(client, "POST", path;
                       body=JSON.json(body), content_type="application/json")
    page = JSON.parse(IOBuffer(resp.body))
    job_ref = page["jobReference"]
    job_id = String(job_ref["jobId"])
    location = haskey(job_ref, "location") ? String(job_ref["location"]) : nothing

    deadline = time() + Float64(poll_timeout)
    poll_interval = 0.2
    while !get(page, "jobComplete", true)
        if time() >= deadline
            throw(GoogleApiCore.TimeoutError(
                "BigQuery job $(job_id) did not complete", Float64(poll_timeout)))
        end
        sleep(poll_interval)
        poll_interval = min(poll_interval * 1.5, 5.0)
        page = _get_results_page(client, job_id, nothing, location; max_results=max_results)
    end
    fields = _parse_schema(page)
    first_dict = Dict{String, Any}(String(k) => v for (k, v) in page)
    return QueryPageIterator(client, job_id, location, max_results, fields, first_dict)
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


function _collect_json(client::BQClient, first_page, job_id, location, max_results,
                       deadline::Float64, poll_timeout::Float64)
    out = NamedTuple[]
    page = first_page
    poll_interval = 0.2
    # The schema is only present once the job is complete, so it must be
    # parsed from the first *complete* page (the initial jobs.query response
    # carries no schema when jobComplete=false).
    schema_fields = nothing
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
        if schema_fields === nothing
            schema_fields = _parse_schema(page)
        end
        rows = get(page, "rows", nothing)
        if rows !== nothing
            for row in rows
                push!(out, _row_to_namedtuple(row, schema_fields))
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
