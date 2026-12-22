# load.jl — Data loading (Tables.jl, GCS URI) and streaming inserts.

function _json_cell(v)
    v === missing && return nothing
    v === nothing && return nothing
    if v isa Dates.DateTime
        return Dates.format(v, Dates.dateformat"yyyy-mm-ddTHH:MM:SS.sss") * "Z"
    elseif v isa Dates.Date
        return Dates.format(v, Dates.dateformat"yyyy-mm-dd")
    elseif v isa Dates.Time
        return Dates.format(v, Dates.dateformat"HH:MM:SS.sss")
    elseif v isa AbstractVector{UInt8}
        return Base64.base64encode(v)
    elseif v isa NamedTuple
        return Dict{String, Any}(String(k) => _json_cell(getproperty(v, k)) for k in keys(v))
    elseif v isa AbstractVector
        return [_json_cell(x) for x in v]
    else
        return v
    end
end

function _row_to_json_dict(row)
    if row isa AbstractDict
        return Dict{String, Any}(String(k) => _json_cell(v) for (k, v) in row)
    end
    names = Tables.columnnames(row)
    return Dict{String, Any}(String(nm) => _json_cell(Tables.getcolumn(row, nm)) for nm in names)
end

"""
    insert_rows(client, dataset_id, table_id, rows;
                skip_invalid_rows=false, ignore_unknown_values=false,
                row_ids=nothing) -> Vector{Any}

Stream rows directly into an existing BigQuery table via `tabledata.insertAll`.

`rows` may be any `Tables.jl`-compatible table (e.g. `Vector{NamedTuple}`,
`DataFrame`, `NamedTuple` of `Vector`s) or a `Vector{<:AbstractDict}`.
Returns a vector of per-row error entries (empty on full success), matching
Python's `client.insert_rows_json`.
"""
function insert_rows(client::BQClient, dataset_id::AbstractString,
                     table_id::AbstractString, rows;
                     skip_invalid_rows::Bool=false,
                     ignore_unknown_values::Bool=false,
                     row_ids::Union{AbstractVector{<:AbstractString}, Nothing}=nothing)
    row_iter = rows isa AbstractVector{<:AbstractDict} ? rows : Tables.rows(rows)
    entries = Dict{String, Any}[]
    for (idx, r) in enumerate(row_iter)
        entry = Dict{String, Any}("json" => _row_to_json_dict(r))
        if row_ids !== nothing
            entry["insertId"] = String(row_ids[idx])
        end
        push!(entries, entry)
    end
    isempty(entries) && return Any[]

    payload = Dict{String, Any}(
        "rows"                => entries,
        "skipInvalidRows"     => skip_invalid_rows,
        "ignoreUnknownValues" => ignore_unknown_values,
    )
    path = "bigquery/v2/projects/$(client.project_id)/datasets/$(dataset_id)/tables/$(table_id)/insertAll"
    resp = _bq_request(client, "POST", path;
                       body=JSON.json(payload), content_type="application/json")
    doc = JSON.parse(IOBuffer(resp.body))
    return collect(Any, get(doc, "insertErrors", Any[]))
end

"""
    load_table_from_uri(client, source_uris, dataset_id, table_id;
                        source_format="PARQUET", schema=nothing,
                        autodetect=(schema === nothing),
                        write_disposition="WRITE_APPEND",
                        create_disposition="CREATE_IF_NEEDED",
                        poll_timeout=600.0) -> BQJob

Load data from one or more Google Cloud Storage URIs (`gs://...`) into a
BigQuery table and wait for the load job to finish.
"""
function load_table_from_uri(client::BQClient,
                             source_uris::Union{AbstractString, AbstractVector{<:AbstractString}},
                             dataset_id::AbstractString,
                             table_id::AbstractString;
                             source_format::AbstractString="PARQUET",
                             schema::Union{AbstractVector{TableFieldSchema}, Nothing}=nothing,
                             autodetect::Bool=(schema === nothing),
                             write_disposition::AbstractString="WRITE_APPEND",
                             create_disposition::AbstractString="CREATE_IF_NEEDED",
                             poll_timeout::Real=600.0)
    uris = source_uris isa AbstractString ? [String(source_uris)] : collect(String, source_uris)
    lcfg = Dict{String, Any}(
        "sourceUris" => uris,
        "destinationTable" => Dict{String, Any}(
            "projectId" => client.project_id,
            "datasetId" => String(dataset_id),
            "tableId"   => String(table_id),
        ),
        "sourceFormat"      => uppercase(String(source_format)),
        "writeDisposition"  => String(write_disposition),
        "createDisposition" => String(create_disposition),
        "autodetect"        => autodetect,
    )
    if schema !== nothing
        lcfg["schema"] = Dict("fields" => [_field_to_dict(f) for f in schema])
    end
    payload = Dict{String, Any}(
        "configuration" => Dict{String, Any}("load" => lcfg),
        "jobReference"  => Dict{String, Any}("location" => client.location),
    )
    path = "bigquery/v2/projects/$(client.project_id)/jobs"
    resp = _bq_request(client, "POST", path;
                       body=JSON.json(payload), content_type="application/json")
    doc = JSON.parse(IOBuffer(resp.body))
    job_ref = doc["jobReference"]
    job_id = String(job_ref["jobId"])
    loc = haskey(job_ref, "location") ? String(job_ref["location"]) : client.location
    status = get(doc, "status", Dict{String, Any}())
    if String(get(status, "state", "")) == "DONE"
        _check_job_error(doc, job_id)
        return _parse_bq_job(doc)
    end
    return _wait_for_job(client, job_id, loc, poll_timeout)
end

"""
    load_table(client, dataset_id, table_id, table;
               schema=nothing, autodetect=(schema === nothing),
               write_disposition="WRITE_APPEND",
               create_disposition="CREATE_IF_NEEDED",
               poll_timeout=600.0) -> BQJob

Load any `Tables.jl`-compatible table into BigQuery via a multipart
`NEWLINE_DELIMITED_JSON` load job and wait for completion.
"""
function load_table(client::BQClient, dataset_id::AbstractString,
                    table_id::AbstractString, table;
                    schema::Union{AbstractVector{TableFieldSchema}, Nothing}=nothing,
                    autodetect::Bool=(schema === nothing),
                    write_disposition::AbstractString="WRITE_APPEND",
                    create_disposition::AbstractString="CREATE_IF_NEEDED",
                    poll_timeout::Real=600.0)
    lcfg = Dict{String, Any}(
        "destinationTable" => Dict{String, Any}(
            "projectId" => client.project_id,
            "datasetId" => String(dataset_id),
            "tableId"   => String(table_id),
        ),
        "sourceFormat"      => "NEWLINE_DELIMITED_JSON",
        "writeDisposition"  => String(write_disposition),
        "createDisposition" => String(create_disposition),
        "autodetect"        => autodetect,
    )
    if schema !== nothing
        lcfg["schema"] = Dict("fields" => [_field_to_dict(f) for f in schema])
    end
    meta = Dict{String, Any}(
        "configuration" => Dict{String, Any}("load" => lcfg),
        "jobReference"  => Dict{String, Any}("location" => client.location),
    )

    ndjson_buf = IOBuffer()
    for row in Tables.rows(table)
        println(ndjson_buf, JSON.json(_row_to_json_dict(row)))
    end

    boundary = "bq_multipart_$(hash(time_ns()))"
    body_buf = IOBuffer()
    write(body_buf, "--", boundary, "\r\n")
    write(body_buf, "Content-Type: application/json; charset=UTF-8\r\n\r\n")
    write(body_buf, JSON.json(meta), "\r\n")
    write(body_buf, "--", boundary, "\r\n")
    write(body_buf, "Content-Type: application/octet-stream\r\n\r\n")
    write(body_buf, take!(ndjson_buf), "\r\n")
    write(body_buf, "--", boundary, "--\r\n")

    path = "upload/bigquery/v2/projects/$(client.project_id)/jobs"
    resp = _bq_request(client, "POST", path;
                       query=Dict("uploadType" => "multipart"),
                       body=take!(body_buf),
                       content_type="multipart/related; boundary=$(boundary)")
    doc = JSON.parse(IOBuffer(resp.body))
    job_ref = doc["jobReference"]
    job_id = String(job_ref["jobId"])
    loc = haskey(job_ref, "location") ? String(job_ref["location"]) : client.location
    status = get(doc, "status", Dict{String, Any}())
    if String(get(status, "state", "")) == "DONE"
        _check_job_error(doc, job_id)
        return _parse_bq_job(doc)
    end
    return _wait_for_job(client, job_id, loc, poll_timeout)
end
