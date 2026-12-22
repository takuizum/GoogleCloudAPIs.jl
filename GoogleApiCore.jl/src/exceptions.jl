# exceptions.jl

"""
    _parse_api_error_body(body, status) -> String

Extract a human-readable message from a Google Cloud API error response without
leaking the raw payload. Handles the standard REST error envelope
`{"error":{"code":…,"message":…,"status":…}}`.
"""
function _parse_api_error_body(body::Union{String, AbstractVector{UInt8}}, status::Integer)
    body_str = body isa String ? body : String(copy(body))
    try
        j = JSON.parse(body_str)
        if haskey(j, "error")
            e = j["error"]
            if e isa AbstractDict
                code = get(e, "code", status)
                msg  = get(e, "message", "unknown error")
                st   = string(get(e, "status", ""))
                return isempty(st) ? "status=$code: $msg" : "status=$code ($st): $msg"
            elseif e isa AbstractString
                desc = string(get(j, "error_description", ""))
                return isempty(desc) ? "status=$status: $e" : "status=$status: $e — $desc"
            end
        end
    catch
    end
    return "status=$status: $(first(body_str, 200))"
end

"""
    AbstractGoogleAPIError <: Exception

Abstract supertype for all Google Cloud API exceptions thrown by `GoogleApiCore`.
"""
abstract type AbstractGoogleAPIError <: Exception end

"""
    GoogleAPIError(status, message)

Raised when a Google Cloud REST API returns an HTTP error status (4xx / 5xx)
that does not map to a more specific exception subtype.

Fields:
- `status::Int`    — HTTP status code
- `message::String` — sanitized error description
"""
struct GoogleAPIError <: AbstractGoogleAPIError
    status::Int
    message::String
end

Base.showerror(io::IO, e::GoogleAPIError) =
    print(io, "GoogleAPIError($(e.status)): $(e.message)")

"""
    AuthError(message)

Raised for authentication failures (HTTP 401 Unauthorized, invalid credentials,
or missing token).
"""
struct AuthError <: AbstractGoogleAPIError
    message::String
end

Base.showerror(io::IO, e::AuthError) = print(io, "AuthError: $(e.message)")

"""
    PermissionDeniedError(message)

Raised when the authenticated caller lacks permission for the requested
operation (HTTP 403 Forbidden).
"""
struct PermissionDeniedError <: AbstractGoogleAPIError
    message::String
end

Base.showerror(io::IO, e::PermissionDeniedError) =
    print(io, "PermissionDeniedError: $(e.message)")

"""
    NotFoundError(resource)

Raised when the requested resource does not exist (HTTP 404).
"""
struct NotFoundError <: AbstractGoogleAPIError
    resource::String
end

Base.showerror(io::IO, e::NotFoundError) =
    print(io, "NotFoundError: resource not found — $(e.resource)")

"""
    ConflictError(message)

Raised when the request conflicts with the current resource state (HTTP 409,
e.g. creating a resource that already exists).
"""
struct ConflictError <: AbstractGoogleAPIError
    message::String
end

Base.showerror(io::IO, e::ConflictError) = print(io, "ConflictError: $(e.message)")

"""
    PreconditionFailedError(message)

Raised when a conditional request precondition fails (HTTP 412, e.g.
`ifGenerationMatch` mismatch in Cloud Storage).
"""
struct PreconditionFailedError <: AbstractGoogleAPIError
    message::String
end

Base.showerror(io::IO, e::PreconditionFailedError) =
    print(io, "PreconditionFailedError: $(e.message)")

"""
    RateLimitError(message)

Raised when HTTP 429 Too Many Requests persists after exhausting retries.
"""
struct RateLimitError <: AbstractGoogleAPIError
    message::String
end

Base.showerror(io::IO, e::RateLimitError) = print(io, "RateLimitError: $(e.message)")

"""
    TimeoutError(operation, seconds)

Raised when a client-side deadline expires while waiting for a server-side
operation to complete (e.g. polling a BigQuery job or a long-running
operation).

Fields:
- `operation::String` — description of what was being waited on
- `seconds::Float64`  — the deadline that was exceeded, in seconds
"""
struct TimeoutError <: AbstractGoogleAPIError
    operation::String
    seconds::Float64
end

Base.showerror(io::IO, e::TimeoutError) =
    print(io, "TimeoutError: $(e.operation) (waited $(e.seconds)s)")

function _throw_for_status(resp, url::AbstractString)
    st = resp.status
    if st == 401
        throw(AuthError(_parse_api_error_body(resp.body, st)))
    elseif st == 403
        throw(PermissionDeniedError(_parse_api_error_body(resp.body, st)))
    elseif st == 404
        throw(NotFoundError(String(url)))
    elseif st == 409
        throw(ConflictError(_parse_api_error_body(resp.body, st)))
    elseif st == 412
        throw(PreconditionFailedError(_parse_api_error_body(resp.body, st)))
    elseif st == 429
        throw(RateLimitError(_parse_api_error_body(resp.body, st)))
    elseif st >= 400
        throw(GoogleAPIError(st, _parse_api_error_body(resp.body, st)))
    end
    return resp
end
