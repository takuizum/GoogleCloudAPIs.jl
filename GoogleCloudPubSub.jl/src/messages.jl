"""
    PubSubMessage

Represents a Pub/Sub message. Used both for publishing (only `data` and
`attributes` are sent) and for receiving (server populates `message_id`,
`publish_time`, and `ack_id`).
"""
struct PubSubMessage
    data::Vector{UInt8}
    attributes::Dict{String, String}
    message_id::Union{String, Nothing}
    publish_time::Union{String, Nothing}
    ack_id::Union{String, Nothing}
end

PubSubMessage(data::AbstractVector{UInt8}; attributes::AbstractDict=Dict{String,String}()) =
    PubSubMessage(Vector{UInt8}(data), Dict{String,String}(attributes), nothing, nothing, nothing)

PubSubMessage(data::AbstractString; attributes::AbstractDict=Dict{String,String}()) =
    PubSubMessage(Vector{UInt8}(data), Dict{String,String}(attributes), nothing, nothing, nothing)

function _message_to_json(msg::PubSubMessage)
    d = Dict{String, Any}("data" => Base64.base64encode(msg.data))
    if !isempty(msg.attributes)
        d["attributes"] = msg.attributes
    end
    return d
end

"""
    publish(client, topic_id, data) -> String
    publish(client, topic_id, messages::Vector{PubSubMessage}) -> Vector{String}

Publish one or more messages to a topic. Returns the message ID(s) assigned
by the server.

`data` may be a `Vector{UInt8}`, an `AbstractString`, or a `PubSubMessage`.
The single-message variants return a single message ID as `String`.
"""
function publish(client::PubSubClient, topic_id::AbstractString,
                 messages::Vector{PubSubMessage})
    isempty(messages) && return String[]
    body = JSON.json(Dict("messages" => [_message_to_json(m) for m in messages]))
    path = _topic_path(client, topic_id) * ":publish"
    resp = _request(client, "POST", path; body=body, content_type="application/json")
    doc = JSON.parse(IOBuffer(resp.body))
    ids = get(doc, "messageIds", nothing)
    return ids === nothing ? String[] : [String(x) for x in ids]
end

function publish(client::PubSubClient, topic_id::AbstractString, msg::PubSubMessage)
    ids = publish(client, topic_id, [msg])
    return isempty(ids) ? "" : ids[1]
end

publish(client::PubSubClient, topic_id::AbstractString, data::AbstractVector{UInt8};
        attributes::AbstractDict=Dict{String,String}()) =
    publish(client, topic_id, PubSubMessage(data; attributes=attributes))

publish(client::PubSubClient, topic_id::AbstractString, data::AbstractString;
        attributes::AbstractDict=Dict{String,String}()) =
    publish(client, topic_id, PubSubMessage(data; attributes=attributes))

function _parse_pull_message(received)
    msg = received["message"]
    data_b64 = String(get(msg, "data", ""))
    data = isempty(data_b64) ? UInt8[] : Base64.base64decode(data_b64)
    attrs_raw = get(msg, "attributes", nothing)
    attrs = Dict{String, String}()
    if attrs_raw !== nothing
        for (k, v) in attrs_raw
            attrs[String(k)] = String(v)
        end
    end
    return PubSubMessage(
        data,
        attrs,
        haskey(msg, "messageId")   ? String(msg["messageId"])   : nothing,
        haskey(msg, "publishTime") ? String(msg["publishTime"]) : nothing,
        haskey(received, "ackId")  ? String(received["ackId"])  : nothing,
    )
end

function _approx_message_bytes(msg::PubSubMessage)
    n = length(msg.data)
    for (k, v) in msg.attributes
        n += ncodeunits(k) + ncodeunits(v)
    end
    return n
end

"""
    BatchPublisher(client, topic_id; max_messages=100, max_bytes=1_000_000)

Thread-safe batching publisher that buffers messages and automatically sends
them via [`publish`](@ref) whenever `max_messages` or `max_bytes` is reached.
Call [`flush!`](@ref) (or use the `do`-block form) to send any remaining
buffered messages:

```julia
BatchPublisher(ps, "my-topic"; max_messages=50) do bp
    for i in 1:200
        publish(bp, "event-\$i")
    end
end
```
"""
mutable struct BatchPublisher
    client::PubSubClient
    topic_id::String
    max_messages::Int
    max_bytes::Int
    _buffer::Vector{PubSubMessage}
    _buffered_bytes::Int
    _lock::ReentrantLock

    function BatchPublisher(client::PubSubClient, topic_id::AbstractString;
                            max_messages::Int=100, max_bytes::Int=1_000_000)
        max_messages >= 1 || throw(ArgumentError("max_messages must be >= 1"))
        max_bytes >= 1    || throw(ArgumentError("max_bytes must be >= 1"))
        new(client, String(topic_id), max_messages, max_bytes,
            PubSubMessage[], 0, ReentrantLock())
    end
end

function BatchPublisher(f::Function, client::PubSubClient, topic_id::AbstractString; kwargs...)
    bp = BatchPublisher(client, topic_id; kwargs...)
    try
        f(bp)
    finally
        flush!(bp)
    end
end

"""
    flush!(bp::BatchPublisher) -> Vector{String}

Publish all currently buffered messages and return the assigned message IDs.
"""
function flush!(bp::BatchPublisher)
    batch = Base.@lock bp._lock begin
        isempty(bp._buffer) && return String[]
        b = copy(bp._buffer)
        empty!(bp._buffer)
        bp._buffered_bytes = 0
        b
    end
    return publish(bp.client, bp.topic_id, batch)
end

Base.close(bp::BatchPublisher) = (flush!(bp); nothing)

function publish(bp::BatchPublisher, msg::PubSubMessage)
    msg_bytes = _approx_message_bytes(msg)
    to_send = Base.@lock bp._lock begin
        batch = nothing
        if !isempty(bp._buffer) &&
           (length(bp._buffer) >= bp.max_messages ||
            bp._buffered_bytes + msg_bytes > bp.max_bytes)
            batch = copy(bp._buffer)
            empty!(bp._buffer)
            bp._buffered_bytes = 0
        end
        push!(bp._buffer, msg)
        bp._buffered_bytes += msg_bytes
        if length(bp._buffer) >= bp.max_messages || bp._buffered_bytes >= bp.max_bytes
            extra = copy(bp._buffer)
            empty!(bp._buffer)
            bp._buffered_bytes = 0
            batch = batch === nothing ? extra : vcat(batch, extra)
        end
        batch
    end
    to_send === nothing && return String[]
    return publish(bp.client, bp.topic_id, to_send)
end

publish(bp::BatchPublisher, data::Union{AbstractVector{UInt8}, AbstractString};
        attributes::AbstractDict=Dict{String,String}()) =
    publish(bp, PubSubMessage(data; attributes=attributes))
