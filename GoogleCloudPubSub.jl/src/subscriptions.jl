"""
    Subscription

A Cloud Pub/Sub pull subscription. Both `name` and `topic` are fully-qualified
resource names (`"projects/{project}/subscriptions/{id}"` and
`"projects/{project}/topics/{id}"` respectively).
"""
struct Subscription
    name::String   # fully-qualified: "projects/{project}/subscriptions/{id}"
    topic::String  # fully-qualified topic resource name
end

_subscription_path(client::PubSubClient, sub_id::AbstractString) =
    "v1/projects/$(client.project)/subscriptions/$(sub_id)"

"""
    create_subscription(client, subscription_id, topic_id;
                        ack_deadline_seconds=10,
                        enable_message_ordering=false,
                        dead_letter_topic=nothing,
                        max_delivery_attempts=5) -> Subscription

Create a pull subscription bound to `topic_id`, with optional message ordering
and dead-letter policy configuration.
"""
function create_subscription(client::PubSubClient, sub_id::AbstractString,
                              topic_id::AbstractString;
                              ack_deadline_seconds::Int=10,
                              enable_message_ordering::Bool=false,
                              dead_letter_topic::Union{AbstractString, Nothing}=nothing,
                              max_delivery_attempts::Int=5)
    payload = Dict{String, Any}(
        "topic"              => "projects/$(client.project)/topics/$(topic_id)",
        "ackDeadlineSeconds" => ack_deadline_seconds,
    )
    if enable_message_ordering
        payload["enableMessageOrdering"] = true
    end
    if dead_letter_topic !== nothing
        5 <= max_delivery_attempts <= 100 ||
            throw(ArgumentError("max_delivery_attempts must be between 5 and 100"))
        dlq_full = startswith(dead_letter_topic, "projects/") ?
            String(dead_letter_topic) :
            "projects/$(client.project)/topics/$(dead_letter_topic)"
        payload["deadLetterPolicy"] = Dict{String, Any}(
            "deadLetterTopic"     => dlq_full,
            "maxDeliveryAttempts" => max_delivery_attempts,
        )
    end
    body = JSON.json(payload)
    resp = _request(client, "PUT", _subscription_path(client, sub_id);
                    body=body, content_type="application/json")
    doc = JSON.parse(IOBuffer(resp.body))
    return Subscription(
        String(get(doc, "name", "projects/$(client.project)/subscriptions/$(sub_id)")),
        String(get(doc, "topic", "projects/$(client.project)/topics/$(topic_id)")),
    )
end

"""
    get_subscription(client, subscription_id) -> Subscription
"""
function get_subscription(client::PubSubClient, sub_id::AbstractString)
    resp = _request(client, "GET", _subscription_path(client, sub_id))
    doc = JSON.parse(IOBuffer(resp.body))
    return Subscription(String(doc["name"]), String(doc["topic"]))
end

"""
    delete_subscription(client, subscription_id) -> Nothing
"""
function delete_subscription(client::PubSubClient, sub_id::AbstractString)
    _request(client, "DELETE", _subscription_path(client, sub_id))
    return nothing
end

struct SubscriptionListPage <: GoogleApiCore.AbstractPage
    items::Vector{Subscription}
    next_page_token::Union{String, Nothing}
end

GoogleApiCore.get_items(p::SubscriptionListPage) = p.items
GoogleApiCore.get_next_token(p::SubscriptionListPage) = p.next_page_token

function _fetch_subscription_page(client::PubSubClient,
                                   page_token::Union{Nothing, AbstractString})
    q = Dict{String, Any}()
    if page_token !== nothing && !isempty(page_token)
        q["pageToken"] = page_token
    end
    resp = _request(client, "GET", "v1/projects/$(client.project)/subscriptions"; query=q)
    doc = JSON.parse(IOBuffer(resp.body))
    raw = get(doc, "subscriptions", nothing)
    items = if raw === nothing
        Subscription[]
    else
        [Subscription(String(s["name"]), String(get(s, "topic", ""))) for s in raw]
    end
    token = haskey(doc, "nextPageToken") ? String(doc["nextPageToken"]) : nothing
    return SubscriptionListPage(items, token)
end

"""
    list_subscriptions(client) -> PagedIterator{Subscription}
"""
list_subscriptions(client::PubSubClient) =
    GoogleApiCore.PagedIterator(token -> _fetch_subscription_page(client, token))

"""
    pull(client, subscription_id; max_messages=10, return_immediately=true) -> Vector{PubSubMessage}

Pull up to `max_messages` messages from a subscription. Returned messages
include an `ack_id` field which must be passed to [`acknowledge`](@ref) to
permanently remove them from the subscription.

Transient errors (429/5xx) are retried automatically; under Pub/Sub's
at-least-once semantics a retried pull may leave messages from the failed
attempt leased until their ack deadline expires.
"""
function pull(client::PubSubClient, sub_id::AbstractString;
              max_messages::Int=10, return_immediately::Bool=true)
    body = JSON.json(Dict(
        "maxMessages"       => max_messages,
        "returnImmediately" => return_immediately,
    ))
    path = _subscription_path(client, sub_id) * ":pull"
    resp = _request(client, "POST", path; body=body, content_type="application/json",
                    idempotent=true)
    doc = JSON.parse(IOBuffer(resp.body))
    raw = get(doc, "receivedMessages", nothing)
    raw === nothing && return PubSubMessage[]
    return [_parse_pull_message(r) for r in raw]
end

"""
    acknowledge(client, subscription_id, ack_ids::Vector{<:AbstractString}) -> Nothing

Acknowledge one or more messages so the server stops redelivering them.
Transient errors (429/5xx) are retried automatically — re-acking an already
acknowledged message is harmless.
"""
function acknowledge(client::PubSubClient, sub_id::AbstractString,
                     ack_ids::Vector{<:AbstractString})
    isempty(ack_ids) && return nothing
    body = JSON.json(Dict("ackIds" => collect(String, ack_ids)))
    path = _subscription_path(client, sub_id) * ":acknowledge"
    _request(client, "POST", path; body=body, content_type="application/json",
             idempotent=true)
    return nothing
end

# Convenience: acknowledge a single message by passing the message itself.
function acknowledge(client::PubSubClient, sub_id::AbstractString,
                     msg::PubSubMessage)
    msg.ack_id === nothing && return nothing
    return acknowledge(client, sub_id, [msg.ack_id])
end

"""
    create_snapshot(client, snapshot_id, subscription_id) -> String

Create a snapshot of `subscription_id` and return the fully-qualified snapshot
resource name.
"""
function create_snapshot(client::PubSubClient, snapshot_id::AbstractString,
                         sub_id::AbstractString)
    body = JSON.json(Dict(
        "subscription" => "projects/$(client.project)/subscriptions/$(sub_id)",
    ))
    path = "v1/projects/$(client.project)/snapshots/$(snapshot_id)"
    resp = _request(client, "PUT", path; body=body, content_type="application/json")
    doc = JSON.parse(IOBuffer(resp.body))
    return String(get(doc, "name", "projects/$(client.project)/snapshots/$(snapshot_id)"))
end

"""
    delete_snapshot(client, snapshot_id) -> Nothing

Delete a Pub/Sub snapshot.
"""
function delete_snapshot(client::PubSubClient, snapshot_id::AbstractString)
    path = "v1/projects/$(client.project)/snapshots/$(snapshot_id)"
    _request(client, "DELETE", path)
    return nothing
end

"""
    seek(client, subscription_id; time=nothing, snapshot=nothing) -> Nothing

Seek a subscription to either an RFC 3339 timestamp (`time`, e.g.
`"2026-06-01T00:00:00Z"`) or a `snapshot` (short ID or full resource name).
Exactly one of `time` or `snapshot` must be provided.
"""
function seek(client::PubSubClient, sub_id::AbstractString;
              time::Union{AbstractString, Nothing}=nothing,
              snapshot::Union{AbstractString, Nothing}=nothing)
    (time === nothing) == (snapshot === nothing) &&
        throw(ArgumentError("Specify exactly one of `time` or `snapshot`"))
    payload = if time !== nothing
        Dict("time" => String(time))
    else
        snap_full = startswith(snapshot, "projects/") ?
            String(snapshot) : "projects/$(client.project)/snapshots/$(snapshot)"
        Dict("snapshot" => snap_full)
    end
    path = _subscription_path(client, sub_id) * ":seek"
    _request(client, "POST", path; body=JSON.json(payload),
             content_type="application/json", idempotent=true)
    return nothing
end
