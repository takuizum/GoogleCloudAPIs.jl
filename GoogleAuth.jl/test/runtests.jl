using Test
using Aqua
using GoogleAuth
using JSON
using HTTP
using URIs
using Dates
import SHA
import Sockets

# ────────────────────────────────────────────────────────────
# テスト用スタブ: HTTP を一切使わず固定 Token を返す Credentials
# ────────────────────────────────────────────────────────────
struct StubCredentials <: Credentials end
GoogleAuth.get_token(::StubCredentials) = Token("stub-access-token", 3600, "Bearer")

@testset "GoogleAuth.jl" begin
    @testset "Aqua" begin
        Aqua.test_all(GoogleAuth; ambiguities=false, persistent_tasks=false)
    end

    # ── 型の構造 ─────────────────────────────────────────────
    @testset "Token struct" begin
        t = Token("my-token", 3599, "Bearer")
        @test t.access_token == "my-token"
        @test t.expires_in   == 3599
        @test t.token_type   == "Bearer"
    end

    @testset "Credentials subtypes" begin
        sa = ServiceAccountCredentials("proj", "sa@p.iam", "key-id", "private-key", "https://oauth2.googleapis.com/token")
        @test sa isa Credentials
        @test sa.project_id   == "proj"
        @test sa.client_email == "sa@p.iam"

        uc = UserCredentials("client-id", "client-secret", "refresh-token", "authorized_user")
        @test uc isa Credentials
        @test uc.refresh_token == "refresh-token"

        cc = ComputeCredentials()
        @test cc isa Credentials
    end

    # ── authorization_header ─────────────────────────────────
    @testset "authorization_header format" begin
        h = authorization_header(StubCredentials())
        @test h isa Pair{String, String}
        @test h.first  == "Authorization"
        @test h.second == "Bearer stub-access-token"
    end

    @testset "authorization_header uses get_token result" begin
        struct TokenCreds <: Credentials end
        GoogleAuth.get_token(::TokenCreds) = Token("xyz-999", 3600, "Bearer")
        h = authorization_header(TokenCreds())
        @test h.second == "Bearer xyz-999"
    end

    # ── load_credentials_from_file ───────────────────────────
    @testset "load_credentials_from_file: service_account JSON" begin
        json = """
        {
          "type": "service_account",
          "project_id": "my-project",
          "client_email": "sa@my-project.iam.gserviceaccount.com",
          "private_key_id": "key123",
          "private_key": "-----BEGIN RSA PRIVATE KEY-----\\nMIIEowIBAAKCAQ==\\n-----END RSA PRIVATE KEY-----\\n",
          "token_uri": "https://oauth2.googleapis.com/token"
        }
        """
        path = tempname() * ".json"
        write(path, json)
        creds = GoogleAuth.load_credentials_from_file(path)
        rm(path)

        @test creds isa ServiceAccountCredentials
        @test creds.project_id   == "my-project"
        @test creds.client_email == "sa@my-project.iam.gserviceaccount.com"
        @test creds.private_key_id == "key123"
        @test creds.token_uri == "https://oauth2.googleapis.com/token"
    end

    @testset "load_credentials_from_file: authorized_user JSON" begin
        json = """
        {
          "type": "authorized_user",
          "client_id": "cid.apps.googleusercontent.com",
          "client_secret": "csec",
          "refresh_token": "rtoken"
        }
        """
        path = tempname() * ".json"
        write(path, json)
        creds = GoogleAuth.load_credentials_from_file(path)
        rm(path)

        @test creds isa UserCredentials
        @test creds.client_id     == "cid.apps.googleusercontent.com"
        @test creds.refresh_token == "rtoken"
    end

    @testset "load_credentials_from_file: file not found" begin
        @test_throws Exception GoogleAuth.load_credentials_from_file("/nonexistent/path.json")
    end

    @testset "load_credentials_from_file: unknown type" begin
        json = """{"type": "unknown_type"}"""
        path = tempname() * ".json"
        write(path, json)
        @test_throws Exception GoogleAuth.load_credentials_from_file(path)
        rm(path)
    end

    # ── get_application_default via GOOGLE_APPLICATION_CREDENTIALS ──
    @testset "get_application_default via env var" begin
        json = """
        {
          "type": "authorized_user",
          "client_id": "adc-cid",
          "client_secret": "adc-csec",
          "refresh_token": "adc-rtoken"
        }
        """
        path = tempname() * ".json"
        write(path, json)

        old = get(ENV, "GOOGLE_APPLICATION_CREDENTIALS", nothing)
        ENV["GOOGLE_APPLICATION_CREDENTIALS"] = path
        try
            creds = get_application_default()
            @test creds isa CachedCredentials
            @test creds.inner isa UserCredentials
            @test creds.inner.client_id == "adc-cid"
        finally
            if old === nothing
                delete!(ENV, "GOOGLE_APPLICATION_CREDENTIALS")
            else
                ENV["GOOGLE_APPLICATION_CREDENTIALS"] = old
            end
            rm(path)
        end
    end

    # ── ComputeCredentials: メタサーバ不在時は例外 ──────────────
    @testset "get_token(ComputeCredentials) throws outside GCP" begin
        @test_throws Exception get_token(ComputeCredentials())
    end

    # ── CachedCredentials ────────────────────────────────────
    @testset "CachedCredentials wraps and caches" begin
        call_count = Ref(0)
        struct CountingCreds <: Credentials end
        GoogleAuth.get_token(::CountingCreds) = begin
            call_count[] += 1
            Token("counted-token", 3600, "Bearer")
        end

        cached = CachedCredentials(CountingCreds())
        @test cached isa CachedCredentials
        @test cached._token === nothing

        t1 = get_token(cached)
        @test call_count[] == 1
        @test t1.access_token == "counted-token"

        # Second call should use cache — no new fetch
        t2 = get_token(cached)
        @test call_count[] == 1
        @test t2.access_token == "counted-token"

        # authorization_header also uses the cache
        h = authorization_header(cached)
        @test call_count[] == 1
        @test h == ("Authorization" => "Bearer counted-token")
    end

    @testset "CachedCredentials refreshes near expiry" begin
        mutable struct ShortLivedCreds <: Credentials
            n::Int
        end
        GoogleAuth.get_token(c::ShortLivedCreds) = begin
            c.n += 1
            # expires_in = 200 s  →  300 s buffer > 200 s  →  always "expired"
            Token("token-$(c.n)", 200, "Bearer")
        end

        inner = ShortLivedCreds(0)
        cached = CachedCredentials(inner)

        t1 = get_token(cached)
        @test inner.n == 1
        t2 = get_token(cached)   # 200 < 300 buffer → should refresh
        @test inner.n == 2
        @test t2.access_token == "token-2"
    end

    # ── OAuth: PKCE ──────────────────────────────────────────
    @testset "PKCE _pkce_pair defaults" begin
        v, c = GoogleAuth._pkce_pair()
        @test length(v) == 64
        @test all(in(GoogleAuth._PKCE_ALPHABET), v)
        # challenge = base64url(SHA256(verifier))
        @test c == GoogleAuth._base64url(SHA.sha256(codeunits(v)))
        # No padding characters
        @test !occursin('=', c)
        @test !occursin('+', c)
        @test !occursin('/', c)
    end

    @testset "PKCE custom and invalid lengths" begin
        v43, _ = GoogleAuth._pkce_pair(43)
        v128, _ = GoogleAuth._pkce_pair(128)
        @test length(v43) == 43
        @test length(v128) == 128
        @test_throws ArgumentError GoogleAuth._pkce_pair(42)
        @test_throws ArgumentError GoogleAuth._pkce_pair(129)
    end

    @testset "_base64url RFC 4648 §5" begin
        # SHA256 of empty string in url-safe base64 without padding
        h = GoogleAuth._base64url(SHA.sha256(UInt8[]))
        @test h == "47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU"
    end

    @testset "_random_state randomness and shape" begin
        s1 = GoogleAuth._random_state()
        s2 = GoogleAuth._random_state()
        @test s1 != s2
        @test !occursin('=', s1)
        @test length(s1) > 10
    end

    # ── OAuth: URL builder ──────────────────────────────────
    @testset "_build_auth_url has all required params" begin
        url = GoogleAuth._build_auth_url(;
            client_id="cid",
            redirect_uri="http://127.0.0.1:1234/",
            scopes=["scope1", "scope2"],
            state="STATE",
            code_challenge="CHALLENGE",
        )
        @test startswith(url, "https://accounts.google.com/o/oauth2/v2/auth?")
        parsed = URIs.URI(url)
        params = Dict(URIs.queryparampairs(parsed))
        @test params["client_id"]             == "cid"
        @test params["response_type"]         == "code"
        @test params["redirect_uri"]          == "http://127.0.0.1:1234/"
        @test params["scope"]                 == "scope1 scope2"
        @test params["state"]                 == "STATE"
        @test params["code_challenge"]        == "CHALLENGE"
        @test params["code_challenge_method"] == "S256"
        @test params["access_type"]           == "offline"
        @test params["prompt"]                == "consent"
    end

    # ── OAuth: callback server ───────────────────────────────
    @testset "_wait_for_callback success path" begin
        port = GoogleAuth._free_port()
        task = @async GoogleAuth._wait_for_callback(port, "S123", 10)
        sleep(0.3)  # let the server bind
        resp = HTTP.get("http://127.0.0.1:$port/?code=AUTH_CODE&state=S123")
        @test resp.status == 200
        @test occursin("Authentication complete", String(resp.body))
        @test fetch(task) == "AUTH_CODE"
    end

    @testset "_wait_for_callback rejects state mismatch" begin
        port = GoogleAuth._free_port()
        task = @async GoogleAuth._wait_for_callback(port, "GOOD", 10)
        sleep(0.3)
        HTTP.get("http://127.0.0.1:$port/?code=X&state=BAD"; status_exception=false)
        @test_throws Exception fetch(task)
    end

    @testset "_wait_for_callback OAuth error param" begin
        port = GoogleAuth._free_port()
        task = @async GoogleAuth._wait_for_callback(port, "S", 10)
        sleep(0.3)
        HTTP.get("http://127.0.0.1:$port/?error=access_denied"; status_exception=false)
        @test_throws Exception fetch(task)
    end

    @testset "_wait_for_callback times out" begin
        port = GoogleAuth._free_port()
        task = @async GoogleAuth._wait_for_callback(port, "S", 1)  # 1 s
        @test_throws Exception fetch(task)
    end

    # ── OAuth: token exchange ───────────────────────────────
    @testset "_exchange_code posts correct form and parses response" begin
        port = GoogleAuth._free_port()
        received = Ref{Dict{String,String}}()
        server = HTTP.serve!(port) do req
            params = Dict{String,String}()
            for kv in split(String(req.body), '&')
                isempty(kv) && continue
                k, v = split(kv, '='; limit=2)
                params[String(k)] = URIs.unescapeuri(String(v))
            end
            received[] = params
            HTTP.Response(200, ["Content-Type" => "application/json"],
                """{"access_token":"AT","expires_in":3600,"refresh_token":"RT","token_type":"Bearer"}""")
        end
        try
            resp = GoogleAuth._exchange_code(;
                client_id="cid", client_secret="csec", code="CODE",
                code_verifier="VER", redirect_uri="http://127.0.0.1/",
                token_endpoint="http://127.0.0.1:$port/",
            )
            @test String(resp["access_token"])  == "AT"
            @test String(resp["refresh_token"]) == "RT"
            @test resp["expires_in"]            == 3600
            @test received[]["grant_type"]    == "authorization_code"
            @test received[]["code"]          == "CODE"
            @test received[]["client_id"]     == "cid"
            @test received[]["client_secret"] == "csec"
            @test received[]["code_verifier"] == "VER"
            @test received[]["redirect_uri"]  == "http://127.0.0.1/"
        finally
            close(server)
        end
    end

    @testset "_exchange_code raises on non-200" begin
        port = GoogleAuth._free_port()
        server = HTTP.serve!(port) do req
            HTTP.Response(400, """{"error":"invalid_grant"}""")
        end
        try
            @test_throws Exception GoogleAuth._exchange_code(;
                client_id="c", client_secret="s", code="x",
                code_verifier="v", redirect_uri="http://x/",
                token_endpoint="http://127.0.0.1:$port/",
            )
        finally
            close(server)
        end
    end

    # ── OAuth: end-to-end with mocked token endpoint ────────
    @testset "authorize_via_browser end-to-end (mocked)" begin
        token_port = GoogleAuth._free_port()
        token_server = HTTP.serve!(token_port) do _req
            HTTP.Response(200, ["Content-Type" => "application/json"],
                """{"access_token":"E2E_AT","expires_in":3600,"refresh_token":"E2E_RT","token_type":"Bearer"}""")
        end

        callback_port = GoogleAuth._free_port()
        fixed_state = "fixed-state-for-test"

        # Suppress the URL print by redirecting to devnull just for this call.
        auth_task = @async redirect_stdout(devnull) do
            authorize_via_browser(;
                client_id="test-client",
                client_secret="test-secret",
                scopes=["scope1"],
                port=callback_port,
                open_browser=false,
                token_endpoint="http://127.0.0.1:$token_port/",
                state=fixed_state,
                timeout=10,
            )
        end

        try
            sleep(0.3)  # let the callback server bind
            HTTP.get("http://127.0.0.1:$callback_port/?code=E2E_CODE&state=$fixed_state")

            creds = fetch(auth_task)
            @test creds isa CachedCredentials
            @test creds.inner isa UserCredentials
            @test creds.inner.refresh_token == "E2E_RT"
            @test creds.inner.client_id == "test-client"
            @test creds.inner.client_secret == "test-secret"
        finally
            close(token_server)
        end
    end

    @testset "authorize_via_browser starts callback server before opening browser" begin
        token_port = GoogleAuth._free_port()
        token_server = HTTP.serve!(token_port) do _req
            HTTP.Response(200, ["Content-Type" => "application/json"],
                """{"access_token":"RACE_AT","expires_in":3600,"refresh_token":"RACE_RT","token_type":"Bearer"}""")
        end

        callback_port = GoogleAuth._free_port()
        fixed_state = "browser-opens-after-listener"
        opener_calls = Ref(0)

        opener = url -> begin
            opener_calls[] += 1
            parsed = URIs.URI(url)
            params = Dict(URIs.queryparampairs(parsed))
            @test params["redirect_uri"] == "http://127.0.0.1:$callback_port/"
            @test params["state"] == fixed_state
            resp = HTTP.get("http://127.0.0.1:$callback_port/?code=RACE_CODE&state=$fixed_state")
            @test resp.status == 200
            true
        end

        auth_task = @async redirect_stdout(devnull) do
            authorize_via_browser(;
                client_id="test-client",
                client_secret="test-secret",
                scopes=["scope1"],
                port=callback_port,
                open_browser=true,
                browser_opener=opener,
                token_endpoint="http://127.0.0.1:$token_port/",
                state=fixed_state,
                timeout=10,
            )
        end

        try
            creds = fetch(auth_task)
            @test opener_calls[] == 1
            @test creds.inner.refresh_token == "RACE_RT"
        finally
            close(token_server)
        end
    end

    @testset "authorize_via_browser persists ADC when save_adc=true" begin
        token_port = GoogleAuth._free_port()
        token_server = HTTP.serve!(token_port) do _req
            HTTP.Response(200, ["Content-Type" => "application/json"],
                """{"access_token":"AT","expires_in":3600,"refresh_token":"PERSISTED_RT","token_type":"Bearer"}""")
        end
        callback_port = GoogleAuth._free_port()
        fixed_state = "save-adc-state"

        # Redirect HOME so the well-known path lands in a temp dir we control.
        tmp_home = mktempdir()
        old_home = get(ENV, "HOME", nothing)
        ENV["HOME"] = tmp_home
        try
            auth_task = @async redirect_stdout(devnull) do
                authorize_via_browser(;
                    client_id="cid", client_secret="csec",
                    scopes=["scope1"],
                    port=callback_port, open_browser=false,
                    token_endpoint="http://127.0.0.1:$token_port/",
                    state=fixed_state, save_adc=true, timeout=10,
                )
            end
            sleep(0.3)
            HTTP.get("http://127.0.0.1:$callback_port/?code=X&state=$fixed_state")
            creds = fetch(auth_task)
            @test creds.inner.refresh_token == "PERSISTED_RT"

            adc_path = joinpath(tmp_home, ".config", "gcloud", "application_default_credentials.json")
            @test isfile(adc_path)
            payload = JSON.parse(read(adc_path, String))
            @test String(payload["type"])          == "authorized_user"
            @test String(payload["refresh_token"]) == "PERSISTED_RT"
            @test String(payload["client_id"])     == "cid"

            # SEC-003: file must be owner-read/write only (0600)
            if !Sys.iswindows()
                file_mode = stat(adc_path).mode & 0o777
                @test file_mode == 0o600
            end
        finally
            if old_home === nothing
                delete!(ENV, "HOME")
            else
                ENV["HOME"] = old_home
            end
            rm(tmp_home; recursive=true, force=true)
            close(token_server)
        end
    end

    # ── SEC-001: Base.show redaction ────────────────────────
    @testset "ServiceAccountCredentials show redacts private_key" begin
        sa = ServiceAccountCredentials("proj", "sa@p.iam", "key-id",
                                        "SUPER_SECRET_PRIVATE_KEY", "https://token/")
        s = sprint(show, sa)
        @test occursin("sa@p.iam", s)
        @test occursin("proj", s)
        @test !occursin("SUPER_SECRET_PRIVATE_KEY", s)
        @test !occursin("key-id", s)
        @test occursin("<redacted>", s)
    end

    @testset "UserCredentials show redacts secrets" begin
        uc = UserCredentials("cid", "MY_CLIENT_SECRET", "MY_REFRESH_TOKEN", "authorized_user")
        s = sprint(show, uc)
        @test !occursin("MY_CLIENT_SECRET", s)
        @test !occursin("MY_REFRESH_TOKEN", s)
        @test occursin("<redacted>", s)
    end

    @testset "Token show redacts access_token" begin
        t = Token("REAL_ACCESS_TOKEN_VALUE", 3600, "Bearer")
        s = sprint(show, t)
        @test occursin("Bearer", s)
        @test occursin("3600", s)
        @test !occursin("REAL_ACCESS_TOKEN_VALUE", s)
        @test occursin("<redacted>", s)
    end

    @testset "CachedCredentials show does not leak inner token" begin
        struct LeakyCreds <: Credentials end
        GoogleAuth.get_token(::LeakyCreds) = Token("CACHED_SECRET_TOKEN", 3600, "Bearer")
        cached = CachedCredentials(LeakyCreds())
        get_token(cached)  # populate the cache
        s = sprint(show, cached)
        @test !occursin("CACHED_SECRET_TOKEN", s)
        @test occursin("cached=yes", s)
    end

    # ── with_scopes ─────────────────────────────────────────
    @testset "with_scopes returns new SA with scopes set" begin
        sa = ServiceAccountCredentials("proj", "sa@p.iam", "kid", "pk", "https://token/")
        @test isempty(sa.scopes)

        scoped = with_scopes(sa, ["https://www.googleapis.com/auth/bigquery"])
        @test scoped.scopes == ["https://www.googleapis.com/auth/bigquery"]

        # Original unchanged
        @test isempty(sa.scopes)
        # Other fields preserved
        @test scoped.client_email == sa.client_email
        @test scoped.project_id   == sa.project_id
    end

    @testset "with_scopes accepts multiple scopes" begin
        sa = ServiceAccountCredentials("p", "e@p.iam", "k", "pk", "https://token/")
        s1 = "https://www.googleapis.com/auth/bigquery"
        s2 = "https://www.googleapis.com/auth/cloud-platform"
        scoped = with_scopes(sa, [s1, s2])
        @test length(scoped.scopes) == 2
        @test s1 in scoped.scopes
        @test s2 in scoped.scopes
    end

    # ── ImpersonatedCredentials ──────────────────────────────
    @testset "ImpersonatedCredentials constructor" begin
        src = CachedCredentials(StubCredentials())
        imp = ImpersonatedCredentials(src, "worker@proj.iam.gserviceaccount.com",
                                      ["https://www.googleapis.com/auth/bigquery"])
        @test imp isa Credentials
        @test imp.target_principal == "worker@proj.iam.gserviceaccount.com"
        @test imp.scopes == ["https://www.googleapis.com/auth/bigquery"]
        @test imp.lifetime == 3600
    end

    @testset "ImpersonatedCredentials custom lifetime" begin
        src = CachedCredentials(StubCredentials())
        imp = ImpersonatedCredentials(src, "sa@proj.iam.gserviceaccount.com",
                                      ["https://www.googleapis.com/auth/cloud-platform"];
                                      lifetime=600)
        @test imp.lifetime == 600
    end

    @testset "ImpersonatedCredentials rejects invalid lifetime" begin
        src = CachedCredentials(StubCredentials())
        @test_throws ArgumentError ImpersonatedCredentials(src, "sa@p.iam",
                                       ["scope"]; lifetime=0)
        @test_throws ArgumentError ImpersonatedCredentials(src, "sa@p.iam",
                                       ["scope"]; lifetime=3601)
    end

    @testset "ImpersonatedCredentials with_scopes" begin
        src = StubCredentials()
        imp = ImpersonatedCredentials(src, "sa@p.iam",
                                      ["https://www.googleapis.com/auth/cloud-platform"])
        scoped = with_scopes(imp, ["https://www.googleapis.com/auth/bigquery"])
        @test scoped.scopes == ["https://www.googleapis.com/auth/bigquery"]
        @test imp.scopes    == ["https://www.googleapis.com/auth/cloud-platform"]  # unchanged
        @test scoped.target_principal == imp.target_principal
        @test scoped.lifetime         == imp.lifetime
    end

    @testset "ImpersonatedCredentials show redacts nothing sensitive" begin
        src = StubCredentials()
        imp = ImpersonatedCredentials(src, "worker@proj.iam.gserviceaccount.com",
                                      ["https://www.googleapis.com/auth/bigquery"])
        s = sprint(show, imp)
        @test occursin("worker@proj.iam.gserviceaccount.com", s)
        @test !occursin("stub-access-token", s)
    end

    @testset "ImpersonatedCredentials get_token (mocked IAM API)" begin
        iam_port = GoogleAuth._free_port()
        received = Ref{Dict{String,Any}}()
        received_auth = Ref{String}("")

        expire_dt = Dates.now(UTC) + Dates.Second(3600)
        expire_str = Dates.format(expire_dt, "yyyy-mm-ddTHH:MM:SS") * "Z"

        iam_server = HTTP.serve!(iam_port) do req
            received[]      = JSON.parse(String(req.body))
            received_auth[] = something(HTTP.header(req, "Authorization"), "")
            resp_body = JSON.json(Dict(
                "accessToken" => "IMPERSONATED_TOKEN",
                "expireTime"  => expire_str,
            ))
            HTTP.Response(200, ["Content-Type" => "application/json"], resp_body)
        end

        try
            # _iam_base_url is injected so requests go to the mock server.
            imp = ImpersonatedCredentials(
                StubCredentials(),
                "worker@proj.iam.gserviceaccount.com",
                ["https://www.googleapis.com/auth/bigquery"];
                lifetime=600,
                _iam_base_url="http://127.0.0.1:$iam_port",
            )

            token = get_token(imp)

            @test token.access_token == "IMPERSONATED_TOKEN"
            @test token.token_type   == "Bearer"
            @test token.expires_in   > 3000  # ≈ 3600 with some tolerance

            # Verify the request body sent to IAM
            @test received[]["scope"]    == ["https://www.googleapis.com/auth/bigquery"]
            @test received[]["lifetime"] == "600s"

            # Verify the source token was forwarded as Authorization header
            @test received_auth[] == "Bearer stub-access-token"
        finally
            close(iam_server)
        end
    end

    @testset "ImpersonatedCredentials get_token: IAM error is sanitized" begin
        iam_port = GoogleAuth._free_port()
        iam_server = HTTP.serve!(iam_port) do _req
            HTTP.Response(403,
                ["Content-Type" => "application/json"],
                """{"error":{"code":403,"message":"Permission denied","status":"PERMISSION_DENIED"}}""")
        end
        try
            imp = ImpersonatedCredentials(
                StubCredentials(), "sa@p.iam", ["scope"];
                _iam_base_url="http://127.0.0.1:$iam_port",
            )
            err = try get_token(imp); nothing catch e; e end
            @test err !== nothing
            msg = sprint(showerror, err)
            @test occursin("Permission denied", msg)
            @test !occursin("""{"error":{""", msg)  # raw body not leaked
        finally
            close(iam_server)
        end
    end

    # ── ExternalAccountCredentials (Workload Identity Federation) ──
    @testset "ExternalAccountCredentials constructor from dict" begin
        d = Dict(
            "type"               => "external_account",
            "audience"           => "//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/gha",
            "subject_token_type" => "urn:ietf:params:oauth:token-type:jwt",
            "credential_source"  => Dict("file" => "/tmp/token.txt"),
        )
        c = ExternalAccountCredentials(d)
        @test c isa Credentials
        @test c.token_url == "https://sts.googleapis.com/v1/token"  # default
        @test c.service_account_impersonation_url === nothing
        @test isempty(c.scopes)

        c2 = with_scopes(c, ["https://www.googleapis.com/auth/bigquery"])
        @test c2.scopes == ["https://www.googleapis.com/auth/bigquery"]
        @test c2.audience == c.audience
    end

    @testset "ExternalAccountCredentials rejects unsupported sources" begin
        base = Dict(
            "audience"           => "aud",
            "subject_token_type" => "urn:ietf:params:oauth:token-type:jwt",
        )
        aws = merge(base, Dict("credential_source" => Dict("environment_id" => "aws1")))
        @test_throws ErrorException ExternalAccountCredentials(aws)
        execu = merge(base, Dict("credential_source" => Dict("executable" => Dict("command" => "x"))))
        @test_throws ErrorException ExternalAccountCredentials(execu)
        empty_src = merge(base, Dict("credential_source" => Dict{String,Any}()))
        @test_throws ErrorException ExternalAccountCredentials(empty_src)
        missing_aud = Dict("subject_token_type" => "jwt",
                           "credential_source" => Dict("file" => "/x"))
        @test_throws ErrorException ExternalAccountCredentials(missing_aud)
    end

    @testset "ExternalAccountCredentials show redacts" begin
        c = ExternalAccountCredentials("my-audience", "urn:ietf:params:oauth:token-type:jwt",
                                       "https://sts.googleapis.com/v1/token",
                                       Dict("file" => "/secret/path/token"))
        s = sprint(show, c)
        @test occursin("my-audience", s)
        @test occursin("source=<file>", s)
        @test !occursin("/secret/path/token", s)
    end

    @testset "_fetch_subject_token: file text / file json" begin
        mktempdir() do dir
            txt = joinpath(dir, "tok.txt")
            write(txt, "RAW-TOKEN\n")
            @test GoogleAuth._fetch_subject_token(Dict("file" => txt)) == "RAW-TOKEN"

            js = joinpath(dir, "tok.json")
            write(js, """{"value":"JSON-TOKEN","other":1}""")
            src = Dict("file" => js,
                       "format" => Dict("type" => "json",
                                        "subject_token_field_name" => "value"))
            @test GoogleAuth._fetch_subject_token(src) == "JSON-TOKEN"

            bad = Dict("file" => js,
                       "format" => Dict("type" => "json",
                                        "subject_token_field_name" => "nope"))
            @test_throws ErrorException GoogleAuth._fetch_subject_token(bad)
            @test_throws ErrorException GoogleAuth._fetch_subject_token(
                Dict("file" => joinpath(dir, "missing.txt")))
        end
    end

    @testset "_fetch_subject_token: url with headers (mock)" begin
        port = GoogleAuth._free_port()
        seen_header = Ref{String}("")
        server = HTTP.serve!(port) do req
            seen_header[] = something(HTTP.header(req, "Metadata"), "")
            HTTP.Response(200, ["Content-Type" => "application/json"],
                          """{"value":"URL-TOKEN"}""")
        end
        try
            src = Dict(
                "url"     => "http://127.0.0.1:$port/oidc",
                "headers" => Dict("Metadata" => "True"),
                "format"  => Dict("type" => "json",
                                  "subject_token_field_name" => "value"),
            )
            @test GoogleAuth._fetch_subject_token(src) == "URL-TOKEN"
            @test seen_header[] == "True"
        finally
            close(server)
        end
    end

    @testset "WIF get_token: STS exchange without impersonation (mock)" begin
        sts_port = GoogleAuth._free_port()
        received = Ref{Dict{String,String}}()
        sts_server = HTTP.serve!(sts_port) do req
            pairs = URIs.queryparampairs(String(req.body))
            received[] = Dict(String(k) => String(v) for (k, v) in pairs)
            HTTP.Response(200, ["Content-Type" => "application/json"],
                          JSON.json(Dict("access_token" => "STS-TOKEN",
                                         "expires_in"   => 3599,
                                         "token_type"   => "Bearer")))
        end
        try
            mktempdir() do dir
                tok = joinpath(dir, "oidc.txt")
                write(tok, "SUBJECT-TOKEN")
                creds = ExternalAccountCredentials(
                    "my-audience", "urn:ietf:params:oauth:token-type:jwt",
                    "http://127.0.0.1:$sts_port/v1/token",
                    Dict("file" => tok);
                    scopes=["https://www.googleapis.com/auth/devstorage.read_only"],
                )
                token = get_token(creds)
                @test token.access_token == "STS-TOKEN"
                @test token.expires_in == 3599

                @test received[]["grant_type"] ==
                      "urn:ietf:params:oauth:grant-type:token-exchange"
                @test received[]["audience"] == "my-audience"
                @test received[]["subject_token"] == "SUBJECT-TOKEN"
                @test received[]["subject_token_type"] ==
                      "urn:ietf:params:oauth:token-type:jwt"
                @test received[]["requested_token_type"] ==
                      "urn:ietf:params:oauth:token-type:access_token"
                @test received[]["scope"] ==
                      "https://www.googleapis.com/auth/devstorage.read_only"
            end
        finally
            close(sts_server)
        end
    end

    @testset "WIF get_token: STS + impersonation chain (mock)" begin
        sts_port = GoogleAuth._free_port()
        sts_server = HTTP.serve!(sts_port) do _req
            HTTP.Response(200, ["Content-Type" => "application/json"],
                          JSON.json(Dict("access_token" => "STS-TOKEN",
                                         "expires_in"   => 600,
                                         "token_type"   => "Bearer")))
        end

        iam_port = GoogleAuth._free_port()
        seen_auth = Ref{String}("")
        expire_str = Dates.format(Dates.now(UTC) + Dates.Second(3600),
                                  "yyyy-mm-ddTHH:MM:SS") * "Z"
        iam_server = HTTP.serve!(iam_port) do req
            seen_auth[] = something(HTTP.header(req, "Authorization"), "")
            HTTP.Response(200, ["Content-Type" => "application/json"],
                          JSON.json(Dict("accessToken" => "FINAL-TOKEN",
                                         "expireTime"  => expire_str)))
        end
        try
            mktempdir() do dir
                tok = joinpath(dir, "oidc.txt")
                write(tok, "SUBJECT-TOKEN")
                creds = ExternalAccountCredentials(
                    "aud", "urn:ietf:params:oauth:token-type:jwt",
                    "http://127.0.0.1:$sts_port/v1/token",
                    Dict("file" => tok);
                    service_account_impersonation_url =
                        "http://127.0.0.1:$iam_port/v1/projects/-/serviceAccounts/sa@p.iam:generateAccessToken",
                )
                token = get_token(creds)
                @test token.access_token == "FINAL-TOKEN"
                @test token.expires_in > 3000
                # STS トークンが impersonation 呼び出しの Bearer になる
                @test seen_auth[] == "Bearer STS-TOKEN"
            end
        finally
            close(sts_server)
            close(iam_server)
        end
    end

    @testset "WIF get_token: STS error is sanitized, no token leak" begin
        sts_port = GoogleAuth._free_port()
        sts_server = HTTP.serve!(sts_port) do _req
            HTTP.Response(400, ["Content-Type" => "application/json"],
                          """{"error":"invalid_grant","error_description":"Invalid audience."}""")
        end
        try
            mktempdir() do dir
                tok = joinpath(dir, "oidc.txt")
                write(tok, "SECRET-SUBJECT-TOKEN")
                creds = ExternalAccountCredentials(
                    "aud", "urn:ietf:params:oauth:token-type:jwt",
                    "http://127.0.0.1:$sts_port/v1/token",
                    Dict("file" => tok),
                )
                err = try get_token(creds); nothing catch e; e end
                @test err !== nothing
                msg = sprint(showerror, err)
                @test occursin("invalid_grant", msg)
                @test !occursin("SECRET-SUBJECT-TOKEN", msg)
            end
        finally
            close(sts_server)
        end
    end

    @testset "ADC dispatches external_account to WIF" begin
        mktempdir() do dir
            tok = joinpath(dir, "oidc.txt")
            write(tok, "T")
            adc = joinpath(dir, "adc.json")
            write(adc, JSON.json(Dict(
                "type"               => "external_account",
                "audience"           => "//iam.googleapis.com/projects/1/pools/p/providers/x",
                "subject_token_type" => "urn:ietf:params:oauth:token-type:jwt",
                "token_url"          => "https://sts.googleapis.com/v1/token",
                "credential_source"  => Dict("file" => tok),
            )))
            old = get(ENV, "GOOGLE_APPLICATION_CREDENTIALS", nothing)
            ENV["GOOGLE_APPLICATION_CREDENTIALS"] = adc
            try
                creds = get_application_default()
                @test creds isa CachedCredentials{ExternalAccountCredentials}
            finally
                old === nothing ? delete!(ENV, "GOOGLE_APPLICATION_CREDENTIALS") :
                                  (ENV["GOOGLE_APPLICATION_CREDENTIALS"] = old)
            end
        end
    end

    # ── SEC-002: error message sanitization ─────────────────
    @testset "_parse_google_error_body: Google API envelope" begin
        body = """{"error":{"code":403,"message":"Permission denied","status":"PERMISSION_DENIED"}}"""
        msg = GoogleAuth._parse_google_error_body(body, 403)
        @test occursin("403", msg)
        @test occursin("Permission denied", msg)
        @test occursin("PERMISSION_DENIED", msg)
    end

    @testset "_parse_google_error_body: OAuth error format" begin
        body = """{"error":"invalid_grant","error_description":"Token has been revoked."}"""
        msg = GoogleAuth._parse_google_error_body(body, 400)
        @test occursin("invalid_grant", msg)
        @test occursin("Token has been revoked", msg)
    end

    @testset "_parse_google_error_body: non-JSON fallback truncates" begin
        body = "A" ^ 300
        msg = GoogleAuth._parse_google_error_body(body, 500)
        @test occursin("500", msg)
        @test length(msg) < 300  # truncated
    end

    # ── Issue #49: quota_project_id, x-goog-user-project, CLOUDSDK_CONFIG, impersonated ADC, default_project_id ──
    @testset "quota_project_id & x-goog-user-project in make_signer" begin
        uc = UserCredentials(Dict(
            "type"             => "authorized_user",
            "client_id"        => "cid",
            "client_secret"    => "csec",
            "refresh_token"    => "rt",
            "quota_project_id" => "my-quota-proj",
        ))
        @test quota_project_id(uc) == "my-quota-proj"
        @test quota_project_id(CachedCredentials(uc)) == "my-quota-proj"

        # Without quota_project_id
        uc_no_qp = UserCredentials("cid", "csec", "rt", "authorized_user")
        @test quota_project_id(uc_no_qp) === nothing

        # Signer injects x-goog-user-project when quota_project_id is set
        imp = ImpersonatedCredentials(StubCredentials(), "sa@p.iam", ["scope"];
                                      quota_project_id="imp-quota-proj")
        @test quota_project_id(imp) == "imp-quota-proj"
        @test quota_project_id(with_scopes(imp, ["other"])) == "imp-quota-proj"

        # Stub credentials with a custom quota_project_id method to test make_signer without HTTP
        struct QuotaStubCreds <: Credentials end
        GoogleAuth.get_token(::QuotaStubCreds) = Token("q-tok", 3600, "Bearer")
        GoogleAuth.quota_project_id(::QuotaStubCreds) = "billing-proj-123"

        signer = make_signer(QuotaStubCreds())
        req = HTTP.Request("GET", "https://example.com/", Pair{String,String}[], UInt8[])
        signer(req)
        hdrs = Dict(lowercase(k) => v for (k, v) in req.headers)
        @test hdrs["authorization"] == "Bearer q-tok"
        @test hdrs["x-goog-user-project"] == "billing-proj-123"

        # Does not duplicate x-goog-user-project if already present
        req2 = HTTP.Request("GET", "https://example.com/",
                            ["X-Goog-User-Project" => "explicit-proj"], UInt8[])
        signer(req2)
        qp_headers = [v for (k, v) in req2.headers if lowercase(k) == "x-goog-user-project"]
        @test qp_headers == ["explicit-proj"]
    end

    @testset "CLOUDSDK_CONFIG overrides well-known ADC path" begin
        old = get(ENV, "CLOUDSDK_CONFIG", nothing)
        ENV["CLOUDSDK_CONFIG"] = "/tmp/custom-gcloud-cfg"
        try
            @test GoogleAuth.get_well_known_file_path() ==
                  joinpath("/tmp/custom-gcloud-cfg", "application_default_credentials.json")
        finally
            old === nothing ? delete!(ENV, "CLOUDSDK_CONFIG") : (ENV["CLOUDSDK_CONFIG"] = old)
        end
    end

    @testset "ADC dispatches impersonated_service_account JSON" begin
        mktempdir() do dir
            adc = joinpath(dir, "adc.json")
            write(adc, JSON.json(Dict(
                "type" => "impersonated_service_account",
                "service_account_impersonation_url" =>
                    "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/worker@proj.iam.gserviceaccount.com:generateAccessToken",
                "quota_project_id" => "imp-qp",
                "source_credentials" => Dict(
                    "type"          => "authorized_user",
                    "client_id"     => "cid",
                    "client_secret" => "csec",
                    "refresh_token" => "rt",
                ),
            )))
            creds = GoogleAuth.load_credentials_from_file(adc)
            @test creds isa ImpersonatedCredentials
            @test creds.target_principal == "worker@proj.iam.gserviceaccount.com"
            @test creds.source isa UserCredentials
            @test quota_project_id(creds) == "imp-qp"
        end
    end

    @testset "default_project_id resolution order" begin
        old_gcp = get(ENV, "GOOGLE_CLOUD_PROJECT", nothing)
        old_gc  = get(ENV, "GCLOUD_PROJECT", nothing)
        try
            delete!(ENV, "GOOGLE_CLOUD_PROJECT")
            delete!(ENV, "GCLOUD_PROJECT")

            sa = ServiceAccountCredentials("sa-proj", "sa@p.iam", "k", "pk", "https://token/")
            @test default_project_id(sa) == "sa-proj"
            @test default_project_id(CachedCredentials(sa)) == "sa-proj"

            uc = UserCredentials(Dict(
                "type" => "authorized_user", "client_id" => "c",
                "client_secret" => "s", "refresh_token" => "r",
                "quota_project_id" => "qp-proj",
            ))
            @test default_project_id(uc) == "qp-proj"

            # Env var takes precedence over credentials
            ENV["GCLOUD_PROJECT"] = "gcloud-env-proj"
            @test default_project_id(sa) == "gcloud-env-proj"

            ENV["GOOGLE_CLOUD_PROJECT"] = "gcp-env-proj"
            @test default_project_id(sa) == "gcp-env-proj"
        finally
            old_gcp === nothing ? delete!(ENV, "GOOGLE_CLOUD_PROJECT") : (ENV["GOOGLE_CLOUD_PROJECT"] = old_gcp)
            old_gc  === nothing ? delete!(ENV, "GCLOUD_PROJECT")       : (ENV["GCLOUD_PROJECT"] = old_gc)
        end
    end
end
