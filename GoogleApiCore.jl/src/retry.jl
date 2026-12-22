# retry.jl

"""
    RetryConfig(; initial_delay=1.0, multiplier=2.0, max_delay=60.0, max_attempts=5)

Configuration for exponential-backoff retry behaviour.

| Field | Default | Meaning |
|-------|---------|---------|
| `initial_delay` | `1.0` | Seconds before the first retry |
| `multiplier` | `2.0` | Delay multiplied by this on each subsequent attempt |
| `max_delay` | `60.0` | Upper bound on per-attempt sleep time |
| `max_attempts` | `5` | Maximum total attempts (including the first) |

A 10% random jitter is added to each delay to reduce thundering-herd effects.
"""
Base.@kwdef struct RetryConfig
    initial_delay::Float64 = 1.0
    multiplier::Float64 = 2.0
    max_delay::Float64 = 60.0
    max_attempts::Int = 5
end

"""
    should_retry(method, status; idempotent=false) -> Bool

Determines if a given HTTP request should be retried based on the method and
status code. Only 429 and 5xx responses are retryable. GET and PUT are always
safe to retry; POST (and other methods) are retried only when the caller
declares the request `idempotent` (e.g. Pub/Sub `pull`/`acknowledge`).
"""
function should_retry(method::String, status::Integer; idempotent::Bool=false)
    # Retry on 5xx or 429 Too Many Requests
    if status == 429 || (500 <= status < 600)
        if method == "GET" || method == "PUT" || idempotent
            return true
        end
    end
    return false
end

"""
    _retry_delay(config, attempt, retry_after) -> Float64

Compute the sleep time before the next attempt. When the server sent a
`Retry-After` header with a non-negative integer number of seconds, that value
(capped at `config.max_delay`) takes precedence over the computed exponential
backoff. HTTP-date `Retry-After` values are not parsed and fall back to
backoff. A 10% random jitter is added in both cases.
"""
function _retry_delay(config::RetryConfig, attempt::Int,
                      retry_after::Union{Nothing, AbstractString})
    delay = min(config.initial_delay * (config.multiplier ^ (attempt - 1)), config.max_delay)
    if retry_after !== nothing
        secs = tryparse(Int, strip(retry_after))
        if secs !== nothing && secs >= 0
            delay = min(Float64(secs), config.max_delay)
        end
    end
    return delay + rand() * 0.1 * delay
end

"""
    _is_transient_error(e) -> Bool

Return `true` if `e` is a transient network/transport error (such as a dropped
connection, EOF, or timeout) that is safe to retry for idempotent requests.
"""
function _is_transient_error(e)
    if e isa EOFError || e isa Base.IOError
        return true
    end
    if isdefined(HTTP, :ConnectError) && e isa HTTP.ConnectError
        return true
    end
    if isdefined(HTTP, :TimeoutError) && e isa HTTP.TimeoutError
        return true
    end
    if isdefined(HTTP, :Exceptions) && isdefined(HTTP.Exceptions, :RequestError) &&
       e isa HTTP.Exceptions.RequestError
        return _is_transient_error(e.error)
    end
    return false
end

function _rewind_stream!(stream)
    stream === nothing && return true
    try
        seekstart(stream)
        truncate(stream, 0)
        return true
    catch
        return false
    end
end

"""
    do_request_with_retry(method, url, headers, body; config, sign!, idempotent, kwargs...)

Execute an HTTP request with exponential backoff and jitter.

The optional `sign!` argument is a function `(::HTTP.Request) -> Nothing` that
mutates the request in-place before each attempt — use it to inject auth
headers (e.g. `GoogleAuth.make_signer(creds)`). The request object is rebuilt
from scratch on every retry so that a refreshed token is used automatically.

`idempotent=true` declares that repeating this request is safe, which enables
retry of 429/5xx responses and transient transport errors (dropped connections,
EOF, timeouts) for methods other than GET/PUT (notably POST). A `Retry-After`
header with an integer number of seconds is honoured (capped at
`config.max_delay`).

Streaming is supported via the forwarded `kwargs`:
- An `IO` `body` is streamed as the request body (not buffered into memory);
  such requests are never retried, since a consumed stream cannot be replayed.
- A `response_stream` IO captures the response body incrementally. When a
  retry is needed, the stream is rewound and truncated first; if the stream is
  not seekable/truncatable, the request is not retried so partial bytes from
  the failed attempt never corrupt the output.
"""
function do_request_with_retry(method::String, url::String, headers=[], body="";
                                config::RetryConfig=RetryConfig(),
                                sign! = nothing,
                                idempotent::Bool=false,
                                kwargs...)
    is_io_body = body isa IO
    body_bytes = body isa AbstractString ? Vector{UInt8}(codeunits(body)) :
                 (is_io_body ? UInt8[] : body)
    resp_stream = get(values(kwargs), :response_stream, nothing)
    can_retry_method = method == "GET" || method == "PUT" || idempotent
    attempt = 0
    while true
        attempt += 1

        # Build the request for header signing; pass body_bytes without copying
        # to avoid doubling memory for large payloads, and keep IO bodies
        # separate so they stream instead of being buffered.
        req = HTTP.Request(method, url, copy(headers), is_io_body ? UInt8[] : body_bytes)
        sign! !== nothing && sign!(req)
        send_body = is_io_body ? body : req.body

        resp = try
            # Disable HTTP.jl's own internal retry by default so this loop is
            # the single source of truth (ensuring sign! refreshes tokens,
            # RetryConfig / Retry-After are respected, and non-seekable streams
            # are never silently retried).
            retry_kw = haskey(kwargs, :retry) ? (;) : (; retry=false)
            HTTP.request(req.method, req.target, req.headers, send_body;
                         status_exception=false, retry_kw..., kwargs...)
        catch e
            if !is_io_body && can_retry_method && _is_transient_error(e) &&
               attempt < config.max_attempts && _rewind_stream!(resp_stream)
                sleep_time = _retry_delay(config, attempt, nothing)
                @debug "Request failed with transient error $(typeof(e)). Retrying in $(round(sleep_time, digits=2)) seconds..." attempt max_attempts = config.max_attempts
                sleep(sleep_time)
                continue
            end
            rethrow(e)
        end

        # A consumed IO body cannot be replayed, so never retry those.
        retryable = !is_io_body && should_retry(method, resp.status; idempotent=idempotent)
        if attempt < config.max_attempts && retryable && _rewind_stream!(resp_stream)
            retry_after = HTTP.header(resp, "Retry-After", "")
            sleep_time = _retry_delay(config, attempt,
                                      isempty(retry_after) ? nothing : retry_after)

            @debug "Request failed with status $(resp.status). Retrying in $(round(sleep_time, digits=2)) seconds..." attempt max_attempts = config.max_attempts
            sleep(sleep_time)
            continue
        end

        if resp.status == 401 || resp.status == 403
            throw(AuthError(_parse_api_error_body(resp.body, resp.status)))
        elseif resp.status == 404
            throw(NotFoundError(url))
        elseif resp.status >= 400
            throw(GoogleAPIError(resp.status, _parse_api_error_body(resp.body, resp.status)))
        end
        return resp
    end
end
