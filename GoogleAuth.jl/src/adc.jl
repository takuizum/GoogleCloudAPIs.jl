# adc.jl

"""
Finds the default credentials file path created by `gcloud auth application-default login`.
Respects `CLOUDSDK_CONFIG` when set.
"""
function get_well_known_file_path()
    cloudsdk_config = get(ENV, "CLOUDSDK_CONFIG", "")
    if !isempty(cloudsdk_config)
        return joinpath(cloudsdk_config, "application_default_credentials.json")
    end
    if Sys.iswindows()
        appdata = get(ENV, "APPDATA", "")
        if !isempty(appdata)
            return joinpath(appdata, "gcloud", "application_default_credentials.json")
        end
    else
        return joinpath(homedir(), ".config", "gcloud", "application_default_credentials.json")
    end
    return ""
end

function _load_credentials_from_dict(json_data::AbstractDict, source_desc::AbstractString="JSON")
    cred_type = get(json_data, "type", nothing)
    if cred_type == "service_account"
        return ServiceAccountCredentials(json_data)
    elseif cred_type == "authorized_user"
        return UserCredentials(json_data)
    elseif cred_type == "external_account"
        return ExternalAccountCredentials(json_data)
    elseif cred_type == "impersonated_service_account"
        haskey(json_data, "source_credentials") ||
            error("impersonated_service_account JSON is missing \"source_credentials\"")
        haskey(json_data, "service_account_impersonation_url") ||
            error("impersonated_service_account JSON is missing \"service_account_impersonation_url\"")
        url = String(json_data["service_account_impersonation_url"])
        m = match(r"^(.*)/([^/]+):generateAccessToken$", url)
        m === nothing &&
            error("Invalid service_account_impersonation_url in $source_desc: $url")
        source = _load_credentials_from_dict(json_data["source_credentials"], source_desc)
        return ImpersonatedCredentials(
            source,
            String(m.captures[2]),
            ["https://www.googleapis.com/auth/cloud-platform"];
            _iam_base_url = String(m.captures[1]),
            quota_project_id = _extract_quota_project_id(json_data),
        )
    else
        error("Unknown credential type in file: $source_desc")
    end
end

"""
Loads credentials from a JSON file.
"""
function load_credentials_from_file(path::String)
    if !isfile(path)
        error("Credentials file not found at: $path")
    end

    content = read(path, String)
    json_data = JSON.parse(content)
    return _load_credentials_from_dict(json_data, path)
end

"""
    get_application_default() -> CachedCredentials

Implements the Application Default Credentials (ADC) strategy and wraps the
result in a `CachedCredentials` so the token is cached and auto-renewed.

Search order:
1. `GOOGLE_APPLICATION_CREDENTIALS` environment variable.
2. Well-known file (`~/.config/gcloud/application_default_credentials.json`).
3. Compute Engine / GKE / Cloud Run metadata server.
"""
function get_application_default()::CachedCredentials
    raw = _load_application_default()
    return CachedCredentials(raw)
end

function _load_application_default()::Credentials
    env_path = get(ENV, "GOOGLE_APPLICATION_CREDENTIALS", "")
    if !isempty(env_path)
        return load_credentials_from_file(env_path)
    end

    well_known_path = get_well_known_file_path()
    if !isempty(well_known_path) && isfile(well_known_path)
        return load_credentials_from_file(well_known_path)
    end

    if is_metadata_server_available()
        return ComputeCredentials()
    end

    error("Could not find Application Default Credentials. " *
          "Set GOOGLE_APPLICATION_CREDENTIALS, run `gcloud auth application-default login`, " *
          "or run on Google Cloud Platform.")
end

"""
    default_project_id(creds=nothing) -> Union{String, Nothing}

Resolve the default Google Cloud project ID using the standard precedence:

1. `GOOGLE_CLOUD_PROJECT` or `GCLOUD_PROJECT` environment variable.
2. `project_id` embedded in `ServiceAccountCredentials` (unwrapping `CachedCredentials`).
3. `quota_project_id(creds)` (e.g. from `application_default_credentials.json`).
4. Compute Engine / GKE / Cloud Run metadata server (when running on GCP).

Returns `nothing` if no project ID can be determined.
"""
function default_project_id(creds::Union{Credentials, Nothing}=nothing)::Union{String, Nothing}
    for var in ("GOOGLE_CLOUD_PROJECT", "GCLOUD_PROJECT")
        val = get(ENV, var, "")
        !isempty(val) && return val
    end

    if creds !== nothing
        inner = creds isa CachedCredentials ? creds.inner : creds
        if inner isa ServiceAccountCredentials && !isempty(inner.project_id)
            return inner.project_id
        end
        qp = quota_project_id(creds)
        qp !== nothing && !isempty(qp) && return qp
    end

    if (creds isa ComputeCredentials || creds isa CachedCredentials{ComputeCredentials}) ||
       is_metadata_server_available()
        try
            proj = strip(get_project_id())
            !isempty(proj) && return String(proj)
        catch
        end
    end

    return nothing
end
