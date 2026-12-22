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

function _fetch_object_page(client::Client, bucket::AbstractString,
                            page_token::Union{Nothing, AbstractString};
                            prefix::Union{Nothing, AbstractString}=nothing)
    q = Dict{String, Any}()
    if page_token !== nothing && !isempty(page_token)
        q["pageToken"] = page_token
    end
    if prefix !== nothing
        q["prefix"] = prefix
    end
    resp = _request(client, "GET", "storage/v1/b/$(URIs.escapeuri(bucket))/o"; query=q)
    doc = JSON.parse(IOBuffer(resp.body))
    raw = get(doc, "items", nothing)
    items = raw === nothing ? Object[] : [_parse_object(o) for o in raw]
    token = haskey(doc, "nextPageToken") ? String(doc["nextPageToken"]) : nothing
    return ObjectListPage(items, token)
end

"""
    list_objects(client, bucket; prefix=nothing) -> PagedIterator{Object}
"""
list_objects(client::Client, bucket::AbstractString; prefix=nothing) =
    GoogleApiCore.PagedIterator(token -> _fetch_object_page(client, bucket, token; prefix=prefix))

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
function download_object(client::Client, bucket::AbstractString, name::AbstractString)
    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    resp = _request(client, "GET", path; query=Dict("alt" => "media"))
    return resp.body
end

function download_object(client::Client, bucket::AbstractString, name::AbstractString, io::IO)
    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    _request(client, "GET", path; query=Dict("alt" => "media"), response_stream=io)
    return nothing
end

"""
    download_object_parallel(client, bucket, name;
                             chunk_size=16*1024*1024, concurrency=4) -> Vector{UInt8}
    download_object_parallel(client, bucket, name, dest_path::AbstractString;
                             chunk_size=16*1024*1024, concurrency=4) -> Nothing

Download a large object concurrently using HTTP `Range` requests across up to
`concurrency` parallel tasks. Falls back to a single-stream download when the
object is smaller than or equal to `chunk_size`.
"""
function download_object_parallel(client::Client, bucket::AbstractString, name::AbstractString;
                                  chunk_size::Int=16 * 1024 * 1024,
                                  concurrency::Int=4)
    chunk_size > 0  || throw(ArgumentError("chunk_size must be positive"))
    concurrency > 0 || throw(ArgumentError("concurrency must be positive"))

    meta = get_object(client, bucket, name)
    total = meta.size
    total == 0 && return UInt8[]
    total <= chunk_size && return download_object(client, bucket, name)

    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    url = "$(client.endpoint)/$(path)?alt=media"
    signer = GoogleAuth.make_signer(client.creds; is_emulator=client.is_emulator)

    ranges = Tuple{Int, Int}[]
    pos = 0
    while pos < total
        stop = min(pos + chunk_size - 1, total - 1)
        push!(ranges, (pos, stop))
        pos = stop + 1
    end

    out = Vector{UInt8}(undef, total)
    sem = Base.Semaphore(concurrency)
    tasks = map(ranges) do (start_b, stop_b)
        Threads.@spawn begin
            Base.acquire(sem)
            try
                hdrs = Pair{String, String}["Range" => "bytes=$(start_b)-$(stop_b)"]
                resp = GoogleApiCore.do_request_with_retry("GET", url, hdrs, ""; sign! = signer)
                copyto!(out, start_b + 1, resp.body, 1, length(resp.body))
            finally
                Base.release(sem)
            end
        end
    end
    for t in tasks
        wait(t)
    end
    return out
end

function download_object_parallel(client::Client, bucket::AbstractString,
                                  name::AbstractString, dest_path::AbstractString;
                                  chunk_size::Int=16 * 1024 * 1024,
                                  concurrency::Int=4)
    chunk_size > 0  || throw(ArgumentError("chunk_size must be positive"))
    concurrency > 0 || throw(ArgumentError("concurrency must be positive"))

    meta = get_object(client, bucket, name)
    total = meta.size
    if total <= chunk_size
        open(dest_path, "w") do io
            total > 0 && download_object(client, bucket, name, io)
        end
        return nothing
    end

    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    url = "$(client.endpoint)/$(path)?alt=media"
    signer = GoogleAuth.make_signer(client.creds; is_emulator=client.is_emulator)

    ranges = Tuple{Int, Int}[]
    pos = 0
    while pos < total
        stop = min(pos + chunk_size - 1, total - 1)
        push!(ranges, (pos, stop))
        pos = stop + 1
    end

    io_lock = ReentrantLock()
    sem = Base.Semaphore(concurrency)
    open(dest_path, "w+") do io
        tasks = map(ranges) do (start_b, stop_b)
            Threads.@spawn begin
                Base.acquire(sem)
                try
                    hdrs = Pair{String, String}["Range" => "bytes=$(start_b)-$(stop_b)"]
                    resp = GoogleApiCore.do_request_with_retry("GET", url, hdrs, ""; sign! = signer)
                    Base.@lock io_lock begin
                        seek(io, start_b)
                        write(io, resp.body)
                    end
                finally
                    Base.release(sem)
                end
            end
        end
        for t in tasks
            wait(t)
        end
    end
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
                       content_type::AbstractString="application/octet-stream")
    # IO is passed through so the transport layer streams it; bytes/strings are
    # normalized to a byte vector.
    body = data isa IO ? data : (data isa AbstractString ? Vector{UInt8}(data) : data)
    # GCS uses an upload-specific host on production but the same host on the
    # fake emulator. We always route relative to client.endpoint, which matches
    # both fake-gcs-server and the production "storage.googleapis.com" host
    # (the upload subdomain is reachable via the same canonical hostname).
    path = "upload/storage/v1/b/$(URIs.escapeuri(bucket))/o"
    q = Dict{String, Any}("uploadType" => "media", "name" => name)
    resp = _request(client, "POST", path; query=q, body=body, content_type=content_type)
    return _parse_object(JSON.parse(IOBuffer(resp.body)))
end

"""
    delete_object(client, bucket, name)

Delete an object from a bucket.
"""
function delete_object(client::Client, bucket::AbstractString, name::AbstractString)
    path = "storage/v1/b/$(URIs.escapeuri(bucket))/o/$(URIs.escapeuri(name))"
    _request(client, "DELETE", path)
    return nothing
end
