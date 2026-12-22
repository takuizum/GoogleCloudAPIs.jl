module GoogleAuth

using HTTP
using JSON
using Dates
using JSONWebTokens
using URIs
import Base64
import Random
import SHA
import Sockets

export Credentials, Token, ServiceAccountCredentials, UserCredentials, ComputeCredentials
export ImpersonatedCredentials, CachedCredentials, ExternalAccountCredentials
export get_application_default, get_token, authorization_header, make_signer
export quota_project_id, default_project_id
export with_scopes
export authorize_via_browser, open_url

include("credentials.jl")
include("wif.jl")
include("metadata.jl")
include("adc.jl")
include("browser.jl")
include("oauth.jl")

end # module GoogleAuth
