"""
    Object

Metadata for an object stored in Google Cloud Storage.

Fields: `bucket`, `name`, `size` (bytes), `content_type`, `generation`.
"""
struct Object
    bucket::String
    name::String
    size::Int
    content_type::Union{String, Nothing}
    generation::Union{Int, Nothing}
end

function _parse_object(d)
    Object(
        String(d["bucket"]),
        String(d["name"]),
        haskey(d, "size") ? parse(Int, String(d["size"])) : 0,
        haskey(d, "contentType") ? String(d["contentType"]) : nothing,
        haskey(d, "generation") ? parse(Int, String(d["generation"])) : nothing,
    )
end

struct ObjectListPage <: GoogleApiCore.AbstractPage
    items::Vector{Object}
    next_page_token::Union{String, Nothing}
end

GoogleApiCore.get_items(p::ObjectListPage) = p.items
GoogleApiCore.get_next_token(p::ObjectListPage) = p.next_page_token

function _add_preconditions!(q::Dict{String, Any};
                             if_generation_match::Union{Integer, Nothing}=nothing,
                             if_metageneration_match::Union{Integer, Nothing}=nothing)
    if_generation_match     !== nothing && (q["ifGenerationMatch"]     = string(if_generation_match))
    if_metageneration_match !== nothing && (q["ifMetagenerationMatch"] = string(if_metageneration_match))
    return q
end

function _fetch_object_page(client::Client, bucket::AbstractString,
                            page_token::Union{Nothing, AbstractString};
                            prefix::Union{Nothing, AbstractString}=nothing,
                            delimiter::Union{Nothing, AbstractString}=nothing,
                            fields::Union{Nothing, AbstractString}=nothing,
                            max_results::Union{Nothing, Integer}=nothing)
    q = Dict{String, Any}()
    if page_token !== nothing && !isempty(page_token)
        q["pageToken"] = page_token
    end
    prefix      !== nothing && (q["prefix"]     = String(prefix))
    delimiter   !== nothing && (q["delimiter"]  = String(delimiter))
    fields      !== nothing && (q["fields"]     = String(fields))
    max_results !== nothing && (q["maxResults"] = string(max_results))
    resp = _request(client, "GET", "storage/v1/b/$(URIs.escapeuri(bucket))/o"; query=q)
    doc = JSON.parse(IOBuffer(resp.body))
    raw = get(doc, "items", nothing)
    items = raw === nothing ? Object[] : [_parse_object(o) for o in raw]
    token = haskey(doc, "nextPageToken") ? String(doc["nextPageToken"]) : nothing
    return ObjectListPage(items, token)
end

"""
    list_objects(client, bucket; prefix=nothing, delimiter=nothing,
                 fields=nothing, max_results=nothing) -> PagedIterator{Object}
"""
list_objects(client::Client, bucket::AbstractString;
             prefix=nothing, delimiter=nothing, fields=nothing, max_results=nothing) =
    GoogleApiCore.PagedIterator(token -> _fetch_object_page(
        client, bucket, token;
        prefix=prefix, delimiter=delimiter, fields=fields, max_results=max_results))

"""
    object_exists(client, bucket, name) -> Bool

Return `true` if the object exists in `bucket`, `false` if GCS returns 404.
"""
function object_exists(client::Client, bucket::AbstractString, name::AbstractString)
    try
        get_object(client, bucket, name)
        return true
    catch e
        e isa GoogleApiCore.NotFoundError && return false
        rethrow(e)
    end
end

"""
    get_object(client, bucket, name) -> Object

Fetch object metadata (does not download the object body).
"""
function get_object(client::Client, bucket::AbstractString, name::AbstractString)
    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    resp = _request(client, "GET", path)
    return _parse_object(JSON.parse(IOBuffer(resp.body)))
end

"""
    download_object(client, bucket, name) -> Vector{UInt8}
    download_object(client, bucket, name, io) -> Nothing

Fetch the object body. The second form streams the body directly into the
provided `IO` (e.g. an open file) without buffering the whole object in memory,
so it is suitable for large objects:

```julia
open("local.bin", "w") do io
    download_object(gcs, "my-bucket", "big.bin", io)
end
```
"""
function download_object(client::Client, bucket::AbstractString, name::AbstractString;
                         range::Union{AbstractString, Nothing}=nothing)
    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    if range === nothing
        resp = _request(client, "GET", path; query=Dict("alt" => "media"))
        return resp.body
    end
    url = "$(client.endpoint)/$(path)?alt=media"
    headers = Pair{String, String}["Range" => String(range)]
    resp = GoogleApiCore.do_request_with_retry(
        "GET", url, headers, "";
        sign! = GoogleAuth.make_signer(client.creds; is_emulator=client.is_emulator))
    return resp.body
end

function download_object(client::Client, bucket::AbstractString, name::AbstractString, io::IO;
                         range::Union{AbstractString, Nothing}=nothing)
    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    if range === nothing
        _request(client, "GET", path; query=Dict("alt" => "media"), response_stream=io)
        return nothing
    end
    url = "$(client.endpoint)/$(path)?alt=media"
    headers = Pair{String, String}["Range" => String(range)]
    GoogleApiCore.do_request_with_retry(
        "GET", url, headers, "";
        sign! = GoogleAuth.make_signer(client.creds; is_emulator=client.is_emulator),
        response_stream=io)
    return nothing
end

"""
    upload_object(client, bucket, name, data; content_type="application/octet-stream") -> Object

Simple (non-resumable) upload. `data` may be `Vector{UInt8}`, `AbstractString`,
or `IO`. An `IO` is streamed as the request body without being read into memory
first, so large files can be uploaded from an open handle:

```julia
open("big.bin") do io
    upload_object(gcs, "my-bucket", "big.bin", io)
end
```

Uses `uploadType=media` — for resumable/multipart uploads, see the roadmap.
"""
function upload_object(client::Client, bucket::AbstractString, name::AbstractString,
                       data::Union{AbstractVector{UInt8}, AbstractString, IO};
                       content_type::AbstractString="application/octet-stream",
                       if_generation_match::Union{Integer, Nothing}=nothing,
                       if_metageneration_match::Union{Integer, Nothing}=nothing)
    # IO is passed through so the transport layer streams it; bytes/strings are
    # normalized to a byte vector.
    body = data isa IO ? data : (data isa AbstractString ? Vector{UInt8}(data) : data)
    path = "upload/storage/v1/b/$(URIs.escapeuri(bucket))/o"
    q = Dict{String, Any}("uploadType" => "media", "name" => name)
    _add_preconditions!(q; if_generation_match=if_generation_match,
                           if_metageneration_match=if_metageneration_match)
    resp = _request(client, "POST", path; query=q, body=body, content_type=content_type)
    return _parse_object(JSON.parse(IOBuffer(resp.body)))
end

"""
    upload_object_resumable(client, bucket, name, data;
                            content_type="application/octet-stream",
                            chunk_size=8*1024*1024, metadata=nothing,
                            if_generation_match=nothing,
                            if_metageneration_match=nothing) -> Object

Upload an object using the GCS resumable upload protocol (`uploadType=resumable`).
Data is sent in fixed-size chunks with per-chunk retry, keeping memory usage
bounded even for multi-gigabyte `IO` streams.
"""
function upload_object_resumable(client::Client, bucket::AbstractString, name::AbstractString,
                                 data::Union{AbstractVector{UInt8}, AbstractString, IO};
                                 content_type::AbstractString="application/octet-stream",
                                 chunk_size::Int=8 * 1024 * 1024,
                                 metadata::Union{AbstractDict, Nothing}=nothing,
                                 if_generation_match::Union{Integer, Nothing}=nothing,
                                 if_metageneration_match::Union{Integer, Nothing}=nothing)
    chunk_size > 0 || throw(ArgumentError("chunk_size must be positive"))
    signer = GoogleAuth.make_signer(client.creds; is_emulator=client.is_emulator)

    # 1. Initiate resumable upload session
    init_path = "upload/storage/v1/b/$(URIs.escapeuri(bucket))/o"
    q = Dict{String, Any}("uploadType" => "resumable", "name" => String(name))
    _add_preconditions!(q; if_generation_match=if_generation_match,
                           if_metageneration_match=if_metageneration_match)
    init_url = "$(client.endpoint)/$(init_path)?" * URIs.escapeuri(q)
    init_headers = Pair{String, String}[
        "X-Upload-Content-Type" => String(content_type),
    ]
    init_body = ""
    if metadata !== nothing
        push!(init_headers, "Content-Type" => "application/json; charset=UTF-8")
        init_body = JSON.json(metadata)
    end
    init_resp = GoogleApiCore.do_request_with_retry(
        "POST", init_url, init_headers, init_body; sign! = signer)
    session_uri = HTTP.header(init_resp, "Location", "")
    isempty(session_uri) && error("Resumable upload initiation response missing Location header")

    # 2. Stream chunks to session_uri
    io = data isa IO ? data :
         IOBuffer(data isa AbstractString ? Vector{UInt8}(codeunits(data)) : Vector{UInt8}(data))
    known_total = data isa IO ? nothing :
                  (data isa AbstractString ? ncodeunits(data) : length(data))

    offset = 0
    while true
        chunk = read(io, chunk_size)
        n = length(chunk)
        # Peek whether more bytes follow (for IO of unknown total length)
        is_last = known_total !== nothing ? (offset + n >= known_total) : eof(io)

        total_str = is_last ? string(offset + n) :
                    (known_total !== nothing ? string(known_total) : "*")
        range_hdr = n == 0 ? "bytes */$(total_str)" :
                             "bytes $(offset)-$(offset + n - 1)/$(total_str)"
        put_headers = Pair{String, String}[
            "Content-Type"  => String(content_type),
            "Content-Range" => range_hdr,
        ]
        resp = GoogleApiCore.do_request_with_retry(
            "PUT", session_uri, put_headers, chunk; sign! = signer, idempotent=true)
        offset += n

        if resp.status == 200 || resp.status == 201
            return _parse_object(JSON.parse(IOBuffer(resp.body)))
        elseif resp.status == 308
            is_last && error("GCS returned 308 Resume Incomplete after final chunk")
            continue
        else
            throw(GoogleApiCore.GoogleAPIError(resp.status, "Unexpected resumable upload status"))
        end
    end
end

"""
    copy_object(client, src_bucket, src_name, dst_bucket, dst_name;
                if_generation_match=nothing, if_metageneration_match=nothing) -> Object

Copy an object (including cross-location/large objects) using the GCS
`objects.rewrite` API, following `rewriteToken` until complete.
"""
function copy_object(client::Client,
                     src_bucket::AbstractString, src_name::AbstractString,
                     dst_bucket::AbstractString, dst_name::AbstractString;
                     if_generation_match::Union{Integer, Nothing}=nothing,
                     if_metageneration_match::Union{Integer, Nothing}=nothing)
    path = "storage/v1/b/$(URIs.escapeuri(src_bucket))/o/$(URIs.escapeuri(src_name))" *
           "/rewriteTo/b/$(URIs.escapeuri(dst_bucket))/o/$(URIs.escapeuri(dst_name))"
    token = nothing
    while true
        q = Dict{String, Any}()
        _add_preconditions!(q; if_generation_match=if_generation_match,
                               if_metageneration_match=if_metageneration_match)
        token !== nothing && (q["rewriteToken"] = token)
        resp = _request(client, "POST", path; query=q, idempotent=true)
        doc = JSON.parse(IOBuffer(resp.body))
        if Bool(get(doc, "done", false))
            return _parse_object(doc["resource"])
        end
        token = String(doc["rewriteToken"])
    end
end

"""
    compose_objects(client, bucket, source_names, dst_name;
                    content_type=nothing, if_generation_match=nothing) -> Object

Concatenate up to 32 objects in `bucket` into a new object `dst_name` server-side.
"""
function compose_objects(client::Client, bucket::AbstractString,
                         source_names::AbstractVector{<:AbstractString},
                         dst_name::AbstractString;
                         content_type::Union{AbstractString, Nothing}=nothing,
                         if_generation_match::Union{Integer, Nothing}=nothing)
    payload = Dict{String, Any}(
        "sourceObjects" => [Dict("name" => String(s)) for s in source_names],
    )
    if content_type !== nothing
        payload["destination"] = Dict("contentType" => String(content_type))
    end
    q = Dict{String, Any}()
    _add_preconditions!(q; if_generation_match=if_generation_match)
    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(dst_name))/compose"
    resp = _request(client, "POST", path; query=q,
                    body=JSON.json(payload), content_type="application/json")
    return _parse_object(JSON.parse(IOBuffer(resp.body)))
end

"""
    patch_object(client, bucket, name, metadata;
                 if_generation_match=nothing, if_metageneration_match=nothing) -> Object

Update object metadata via `PATCH`.
"""
function patch_object(client::Client, bucket::AbstractString, name::AbstractString,
                      metadata::AbstractDict;
                      if_generation_match::Union{Integer, Nothing}=nothing,
                      if_metageneration_match::Union{Integer, Nothing}=nothing)
    q = Dict{String, Any}()
    _add_preconditions!(q; if_generation_match=if_generation_match,
                           if_metageneration_match=if_metageneration_match)
    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    resp = _request(client, "PATCH", path; query=q,
                    body=JSON.json(metadata), content_type="application/json")
    return _parse_object(JSON.parse(IOBuffer(resp.body)))
end

"""
    delete_object(client, bucket, name;
                  if_generation_match=nothing, if_metageneration_match=nothing)

Delete an object from a bucket.
"""
function delete_object(client::Client, bucket::AbstractString, name::AbstractString;
                       if_generation_match::Union{Integer, Nothing}=nothing,
                       if_metageneration_match::Union{Integer, Nothing}=nothing)
    q = Dict{String, Any}()
    _add_preconditions!(q; if_generation_match=if_generation_match,
                           if_metageneration_match=if_metageneration_match)
    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    _request(client, "DELETE", path; query=q)
    return nothing
end
