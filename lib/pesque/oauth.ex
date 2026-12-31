defmodule Pesque.OAuth do
  @moduledoc """
  The ATProto OAuth authorization server: PAR, authorize, token, revoke.

  A pushed request is validated up front against the client's own published
  metadata and carries the DPoP key it was pushed with, so the key a session
  is bound to is decided before anybody logs in. Codes are single-use and
  short-lived; sessions are revocable and recorded here hashed. Nothing logs
  a code, a token, a DPoP proof or a password, and none of them reaches the
  database in the clear.
  """

  import Ecto.Query

  alias Pesque.Accounts
  alias Pesque.Accounts.User
  alias Pesque.OAuth.Client
  alias Pesque.OAuth.Grants
  alias Pesque.OAuth.Jwt
  alias Pesque.OAuth.Keys
  alias Pesque.OAuth.Permission
  alias Pesque.OAuth.PermissionSets
  alias Pesque.OAuth.Request
  alias Pesque.OAuth.Scopes
  alias Pesque.OAuth.Token
  alias Pesque.Repo

  @request_uri_prefix "urn:ietf:params:oauth:request_uri:"
  @par_ttl_seconds 300
  @code_ttl_seconds 60
  @access_ttl_seconds 900
  @refresh_ttl_seconds 14 * 24 * 60 * 60

  @doc "Seconds a pushed request stays usable."
  def par_ttl_seconds, do: @par_ttl_seconds

  @doc "Seconds an access token is valid. Under the 30 minutes the spec caps."
  def access_ttl_seconds, do: @access_ttl_seconds

  @doc "The AS metadata document, served at the well-known path."
  def metadata do
    issuer = Pesque.base_url()

    %{
      "issuer" => issuer,
      "authorization_endpoint" => issuer <> "/oauth/authorize",
      "token_endpoint" => issuer <> "/oauth/token",
      "revocation_endpoint" => issuer <> "/oauth/revoke",
      "pushed_authorization_request_endpoint" => issuer <> "/oauth/par",
      "jwks_uri" => issuer <> "/oauth/jwks.json",
      "response_types_supported" => ["code"],
      "response_modes_supported" => ["query", "fragment"],
      "grant_types_supported" => ["authorization_code", "refresh_token"],
      "code_challenge_methods_supported" => ["S256"],
      "token_endpoint_auth_methods_supported" => ["none", "private_key_jwt"],
      "token_endpoint_auth_signing_alg_values_supported" => ["ES256"],
      "scopes_supported" => Scopes.supported(),
      "subject_types_supported" => ["public"],
      "dpop_signing_alg_values_supported" => ["ES256"],
      "authorization_response_iss_parameter_supported" => true,
      "require_pushed_authorization_requests" => true,
      "require_request_uri_registration" => true,
      "client_id_metadata_document_supported" => true
    }
  end

  @doc "The resource server metadata document, which points at this AS."
  def resource_metadata do
    %{
      "resource" => Pesque.base_url(),
      "authorization_servers" => [Pesque.base_url()],
      "bearer_methods_supported" => ["header"],
      "scopes_supported" => Scopes.supported()
    }
  end

  @doc """
  Validates and stores a pushed authorization request.

  The DPoP proof has already been checked by the caller; `jkt` is what it
  produced. Answers {:ok, %{request_uri:, expires_in:}} or {:error, reason}.
  """
  def push_request(params, jkt, client_auth_jkt \\ nil, resolved_metadata \\ nil) do
    with {:ok, client_id} <- required(params, "client_id"),
         {:ok, metadata} <- resolve_metadata(client_id, resolved_metadata),
         :ok <- check_response_type(params),
         :ok <- check_response_mode(params),
         :ok <- check_pkce(params),
         :ok <- check_state(params),
         {:ok, redirect_uri} <- required(params, "redirect_uri"),
         :ok <- check_redirect_uri(metadata, redirect_uri),
         {:ok, scope} <- Scopes.validate(params["scope"]),
         :ok <- check_declared_scope(metadata, scope),
         :ok <- check_login_hint(params["login_hint"]),
         {:ok, request_uri} <-
           store_request(params, client_id, redirect_uri, scope, jkt, client_auth_jkt) do
      {:ok, %{request_uri: request_uri, expires_in: @par_ttl_seconds}}
    end
  end

  defp store_request(params, client_id, redirect_uri, scope, jkt, client_auth_jkt) do
    request_uri = @request_uri_prefix <> random(16)

    attrs = %{
      request_uri_hash: Request.hash(request_uri),
      client_id: client_id,
      redirect_uri: redirect_uri,
      response_mode: params["response_mode"] || "query",
      state: params["state"],
      scope: scope,
      code_challenge: params["code_challenge"],
      code_challenge_method: params["code_challenge_method"],
      login_hint: params["login_hint"],
      dpop_jkt: jkt,
      client_auth_jkt: client_auth_jkt,
      expires_at: DateTime.add(now(), @par_ttl_seconds, :second)
    }

    case Request.changeset(attrs) |> Repo.insert() do
      {:ok, _row} -> {:ok, request_uri}
      {:error, _changeset} -> {:error, :request_not_stored}
    end
  end

  @doc """
  Reads a pushed request for the authorize page.

  Answers {:ok, request} or {:error, reason}. A request that was already
  approved or denied, or that has expired, is refused: it cannot be retried
  into a second code.
  """
  def fetch_request(request_uri, client_id) when is_binary(request_uri) do
    with true <- String.starts_with?(request_uri, @request_uri_prefix),
         {:ok, row} <- load_request(request_uri),
         :ok <- check_client(row, client_id, :invalid_request_uri),
         :ok <- check_request_fresh(row) do
      {:ok, row, request_uri}
    else
      false -> {:error, :invalid_request_uri}
      {:error, reason} -> {:error, reason}
    end
  end

  def fetch_request(_request_uri, _client_id), do: {:error, :invalid_request_uri}

  @doc """
  Approves a pushed request for an account and mints the code.

  The account is the one the caller authenticated as. `login_hint` binds it
  when the client supplied one, so a flow that started with a handle cannot end
  up on a different account than the user asked for. `checked` is what the
  account holder left ticked on the consent page; the granted scope is built
  from it and written in the same conditional update that spends the request,
  so an approved request cannot be approved twice and cannot be re-narrowed
  either.
  """
  def approve(request_uri, client_id, %User{} = user, checked) when is_list(checked) do
    with {:ok, row, _uri} <- fetch_request(request_uri, client_id),
         :ok <- check_hint(row, user),
         {:ok, granted} <- granted_scope(row, checked),
         {:ok, code} <- spend_request(row, user.did, granted) do
      {:ok,
       %{
         redirect_uri: row.redirect_uri,
         state: row.state,
         code: code,
         issuer: Pesque.base_url(),
         response_mode: row.response_mode
       }}
    end
  end

  @doc "Refuses a pushed request, which redirects back with `access_denied`."
  def deny(request_uri, client_id) do
    with {:ok, row, _uri} <- fetch_request(request_uri, client_id),
         true <- deny_request(row) do
      {:ok,
       %{
         redirect_uri: row.redirect_uri,
         state: row.state,
         error: "access_denied",
         response_mode: row.response_mode
       }}
    else
      false -> {:error, :invalid_request_uri}
      {:error, reason} -> {:error, reason}
    end
  end

  defp spend_request(row, did, granted_scope) do
    code = "cod-" <> random(32)

    {count, _} =
      from(r in Request,
        where: r.id == ^row.id and is_nil(r.did) and is_nil(r.code_hash),
        where: r.expires_at > ^now()
      )
      |> Repo.update_all(
        set: [
          did: did,
          code_hash: Request.hash(code),
          code_expires_at: DateTime.add(now(), @code_ttl_seconds, :second),
          granted_scope: granted_scope
        ]
      )

    if count == 1, do: {:ok, code}, else: {:error, :request_already_used}
  end

  # The granted set is atproto plus what the account holder left ticked, and
  # nothing else: a checked value that was never asked for is dropped rather
  # than honored, and one the account holder unticked narrows the grant. The
  # chat scope depends on the generic one, so unchecking the dependency
  # removes the dependent too. The answer is a subset of a request that was
  # already validated at PAR, so validation here passes for the same reason;
  # the one way it can fail is an `include:` whose set stopped being
  # resolvable between PAR and this decision, and that refusal belongs to the
  # decision rather than to a crash at the code exchange.
  defp granted_scope(%Request{scope: scope}, checked) do
    requested =
      scope
      |> String.split(" ", trim: true)
      |> Enum.uniq()
      |> MapSet.new(&canonical_scope/1)

    granted =
      checked
      |> List.wrap()
      |> Enum.uniq()
      |> Enum.filter(fn value ->
        case Permission.parse_scope(value) do
          {:ok, permission} -> MapSet.member?(requested, Permission.serialize(permission))
          {:error, _reason} -> false
        end
      end)

    granted = ["atproto" | granted]

    granted =
      if "transition:generic" in granted,
        do: granted,
        else: List.delete(granted, "transition:chat.bsky")

    Scopes.validate(Enum.join(granted, " "))
  end

  # Two strings name the same permission when they serialize onto the same
  # canonical form, so a checkbox value that rides a different spelling of an
  # asked-for permission is still the asked-for permission.
  defp canonical_scope(scope) do
    case Permission.parse_scope(scope) do
      {:ok, permission} -> Permission.serialize(permission)
      {:error, _reason} -> scope
    end
  end

  # A denial marks the request spent without minting anything. It writes a DID
  # no account has rather than a boolean column, so the "already used" check
  # above is one condition and not two.
  defp deny_request(row) do
    {count, _} =
      from(r in Request, where: r.id == ^row.id and is_nil(r.did) and is_nil(r.code_hash))
      |> Repo.update_all(set: [did: "denied"])

    count == 1
  end

  @doc """
  Exchanges an authorization code for tokens.

  Validates PKCE, binds the session to the DPoP key the request was pushed
  with, and refuses a code that is spent, expired, or presented with a
  different verifier, client or redirect_uri.
  """
  def exchange_code(params, jkt, client_auth_jkt \\ nil) do
    with {:ok, client_id} <- required(params, "client_id"),
         {:ok, code} <- required(params, "code"),
         {:ok, verifier} <- required(params, "code_verifier"),
         {:ok, row} <- load_code(code),
         :ok <- check_client(row, client_id, :invalid_grant),
         :ok <- check_pkce(row, verifier),
         :ok <- check_code_redirect(row, params["redirect_uri"]),
         :ok <- check_jkt(row, jkt),
         :ok <- check_client_auth_jkt(row, client_auth_jkt),
         true <- spend_code(row) do
      # A row approved by an older build has no granted scope; the requested
      # one is what such a flow granted, so that is the fallback.
      issue(
        row.did,
        row.client_id,
        row.granted_scope || row.scope,
        jkt,
        client_auth_jkt,
        nil
      )
    else
      false -> {:error, :invalid_grant}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Rotates a refresh token into a new pair.

  A refresh token that has already been spent is a replay: the whole session is
  revoked and the answer is `invalid_grant`, which is what the reference
  implementation does and what stops a stolen, already-used token from quietly
  renewing itself.
  """
  def refresh(params, jkt, client_auth_jkt \\ nil) do
    with {:ok, client_id} <- required(params, "client_id"),
         {:ok, token} <- required(params, "refresh_token"),
         {:ok, row} <- load_refresh(token),
         :ok <- check_client(row, client_id, :invalid_grant),
         :ok <- check_jkt(row, jkt),
         :ok <- check_client_auth_jkt(row, client_auth_jkt),
         true <- spend_refresh(row) do
      # A refresh recomputes the expansion: the specification says computed
      # permissions may update. An expired set is still served to an existing
      # session; only a set that was never resolved at all fails the refresh.
      issue(
        row.did,
        row.client_id,
        row.scope,
        jkt,
        client_auth_jkt,
        row.session_id,
        allow_expired: true
      )
    else
      false -> {:error, :invalid_grant}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Revokes a token.

  A refresh token revokes its whole session, access token or not: the session
  is the thing a user thinks they ended, and leaving its access tokens live
  after they asked for the session to end is not ending it. An unknown token
  answers `{:ok, nil}` rather than an error, because RFC 7009 says a server
  must not tell a caller whether the token it presented existed.
  """
  def revoke(token, caller) when is_binary(token) do
    case Repo.get_by(Token, token_hash: Token.hash(token)) do
      nil ->
        {:ok, nil}

      %Token{kind: kind} = row ->
        if authorized_to_revoke?(row, caller) do
          revoke_where(if(kind == Token.refresh(), do: row.session_id, else: row.id))
        else
          {:ok, 0}
        end
    end
  end

  def revoke(_token, _caller), do: {:ok, nil}

  defp authorized_to_revoke?(row, %{dpop_jkt: dpop_jkt, client_auth: nil}) do
    secure_equal?(dpop_jkt, row.dpop_jkt)
  end

  defp authorized_to_revoke?(
         row,
         %{
           dpop_jkt: dpop_jkt,
           client_auth: %{client_id: client_id, client_auth_jkt: auth_jkt}
         }
       ) do
    row.client_id == client_id and
      (secure_equal?(dpop_jkt, row.dpop_jkt) or
         (is_binary(row.client_auth_jkt) and secure_equal?(auth_jkt, row.client_auth_jkt)))
  end

  defp authorized_to_revoke?(_row, _caller), do: false

  defp secure_equal?(a, b)
       when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b) do
    :crypto.hash_equals(a, b)
  end

  defp secure_equal?(_a, _b), do: false

  defp revoke_where(session_id) when is_binary(session_id) do
    {count, _} =
      from(t in Token, where: t.session_id == ^session_id and t.revoked == false)
      |> Repo.update_all(set: [revoked: true])

    {:ok, count}
  end

  defp revoke_where(id) do
    {count, _} =
      from(t in Token, where: t.id == ^id and t.revoked == false)
      |> Repo.update_all(set: [revoked: true])

    {:ok, count}
  end

  @doc """
  Revokes every token an account holds, access and refresh alike.

  A password reset goes through here after the row is updated: a reset that
  left the sessions it was killing live would not be a reset. Answers
  {:ok, count}, the number of rows marked revoked, the shape revoke_where/1
  answers.
  """
  def revoke_all(did) do
    {count, _} =
      from(t in Token, where: t.did == ^did and t.revoked == false)
      |> Repo.update_all(set: [revoked: true])

    {:ok, count}
  end

  @doc """
  The live sessions an account holds, one map per session_id.

  Revoked and expired rows are left out. Access and refresh rows are grouped,
  with the earliest insertion and latest expiry, newest session first.
  """
  def list_sessions(did) when is_binary(did) do
    now = now()

    from(t in Token,
      where: t.did == ^did and t.revoked == false and t.expires_at > ^now
    )
    |> Repo.all()
    |> Enum.group_by(& &1.session_id)
    |> Enum.map(fn {session_id, tokens} ->
      newest = Enum.max_by(tokens, &DateTime.to_unix(&1.inserted_at, :microsecond))
      oldest = Enum.min_by(tokens, &DateTime.to_unix(&1.inserted_at, :microsecond))
      latest = Enum.max_by(tokens, &DateTime.to_unix(&1.expires_at, :microsecond))

      %{
        session_id: session_id,
        client_id: newest.client_id,
        scope: newest.scope,
        inserted_at: oldest.inserted_at,
        expires_at: latest.expires_at,
        newest_at: DateTime.to_unix(newest.inserted_at, :microsecond)
      }
    end)
    |> Enum.sort_by(&{&1.newest_at, &1.session_id}, :desc)
    |> Enum.map(&Map.delete(&1, :newest_at))
  end

  @doc """
  Revokes one account's session without touching any other account's rows.

  Answers `{:ok, count}`, the number of unrevoked rows marked.
  """
  def revoke_session(did, session_id) when is_binary(did) and is_binary(session_id) do
    {count, _} =
      from(t in Token,
        where: t.did == ^did and t.session_id == ^session_id and t.revoked == false
      )
      |> Repo.update_all(set: [revoked: true])

    {:ok, count}
  end

  @doc """
  The claims a live access token carries, or {:error, :invalid_token}.

  The signature is checked against this server's published key, then the jti is
  looked up, so a revoked or expired token fails even though its signature is
  perfect. That is the cost of being able to revoke an individual access token,
  and the spec asks for individual revocation.
  """
  def verify_access_token(token) do
    with {:ok, header, claims, input, signature} <- Jwt.decode(token),
         "ES256" <- header["alg"],
         "JWT" <- header["typ"],
         %{pub: pub} <- Keys.keypair(),
         true <- Jwt.verify_es256(input, signature, pub),
         true <- claims["iss"] == Pesque.base_url(),
         true <- is_integer(claims["exp"]) and claims["exp"] > System.system_time(:second),
         {:ok, row} <- live_token(claims["jti"]),
         true <-
           claims["sub"] == row.did and claims["aud"] == row.did and
             claims["client_id"] == row.client_id and
             get_in(claims, ["cnf", "jkt"]) == row.dpop_jkt do
      {:ok,
       claims
       |> Map.put("scope", row.scope)
       |> Map.put("jkt", row.dpop_jkt)
       |> put_grants(row.grants)}
    else
      _ -> {:error, :invalid_token}
    end
  end

  # A token this build issued carries the exact grant string its expansion
  # serialized to, fixed for the token's life and read back rather than
  # recomputed. Rows an older build wrote have none, and their grants are
  # computed from the scope string, which is all such a token ever had.
  defp put_grants(claims, grants) when is_binary(grants), do: Map.put(claims, "grants", grants)
  defp put_grants(claims, _none), do: claims

  @doc "The DPoP key an access token is bound to."
  def jkt(claims), do: get_in(claims, ["cnf", "jkt"])

  defp live_token(jti) when is_binary(jti) do
    case Repo.get_by(Token, jti: jti) do
      %Token{revoked: false, kind: "access", expires_at: expires_at} = row ->
        if DateTime.before?(expires_at, DateTime.utc_now()) do
          {:error, :invalid_token}
        else
          {:ok, row}
        end

      _other ->
        {:error, :invalid_token}
    end
  end

  defp live_token(_jti), do: {:error, :invalid_token}

  # Everything an issued pair needs, in one place, so the code exchange and the
  # refresh cannot drift apart. `allow_expired: true` is the refresh's answer:
  # its sets may serve an existing session on the last resolution they ever
  # got, where an exchange is a new session and takes the strict path.
  defp issue(did, client_id, scope, jkt, client_auth_jkt, session_id, opts \\ []) do
    with {:ok, concrete} <- PermissionSets.resolve_and_expand(Grants.parse(scope), opts) do
      concrete = Enum.map(concrete, &Permission.resolve_self(&1, did))
      grants = Enum.map_join(concrete, " ", &Permission.serialize/1)

      now = System.system_time(:second)
      session_id = session_id || random(16)
      jti = "tok-" <> random(16)
      refresh = "ref-" <> random(32)

      # Keep the wire JWT compact: `scope` and expanded `grants` live on the
      # database row and are restored by `verify_access_token/1`. Clients with
      # dozens of granular scopes (e.g. Tangled's 88 scopes) would otherwise
      # mint multi-kilobyte `Authorization: DPoP ...` headers.
      claims = %{
        "iss" => Pesque.base_url(),
        "sub" => did,
        "aud" => did,
        "jti" => jti,
        "iat" => now,
        "exp" => now + @access_ttl_seconds,
        "client_id" => client_id,
        "cnf" => %{"jkt" => jkt}
      }

      expires_at = DateTime.from_unix!(now + @refresh_ttl_seconds)
      inserted_at = now()
      access = Keys.sign(claims)

      rows = [
        %{
          # Hashed over the token as it is presented, not over the jti inside it:
          # revocation looks a token up by this hash, and a caller revoking an
          # access token holds the signed JWT and nothing else.
          token_hash: Token.hash(access),
          jti: jti,
          kind: Token.access(),
          did: did,
          client_id: client_id,
          scope: scope,
          grants: grants,
          dpop_jkt: jkt,
          client_auth_jkt: client_auth_jkt,
          session_id: session_id,
          expires_at: expires_at,
          inserted_at: inserted_at
        },
        %{
          token_hash: Token.hash(refresh),
          jti: "rt-" <> random(16),
          kind: Token.refresh(),
          did: did,
          client_id: client_id,
          scope: scope,
          # SQLite cannot fill a missing cell from a multi-row insert, and the
          # refresh row has no expansion of its own: it is spent at use, and
          # the pair minted then is what recomputes one.
          grants: nil,
          dpop_jkt: jkt,
          client_auth_jkt: client_auth_jkt,
          session_id: session_id,
          expires_at: expires_at,
          inserted_at: inserted_at
        }
      ]

      case Repo.insert_all(Token, rows) do
        {2, _} ->
          {:ok,
           %{
             "access_token" => access,
             "token_type" => "DPoP",
             "refresh_token" => refresh,
             "expires_in" => @access_ttl_seconds,
             "scope" => scope,
             "sub" => did
           }}

        {_count, _} ->
          {:error, :token_not_stored}
      end
    end
  end

  defp required(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _other -> {:error, {:missing_parameter, key}}
    end
  end

  defp resolve_metadata(client_id, nil), do: Client.resolve(client_id)
  defp resolve_metadata(_client_id, metadata) when is_map(metadata), do: {:ok, metadata}
  defp resolve_metadata(_client_id, _metadata), do: {:error, :invalid_client_metadata}

  defp check_response_type(%{"response_type" => "code"}), do: :ok
  defp check_response_type(_params), do: {:error, :unsupported_response_type}

  defp check_response_mode(%{"response_mode" => mode}) when mode not in ["query", "fragment"],
    do: {:error, :invalid_response_mode}

  defp check_response_mode(_params), do: :ok

  # PKCE is mandatory for every client in this profile and plain is not allowed,
  # so both halves are checked here rather than discovered at exchange time.
  defp check_pkce(%{"code_challenge" => challenge, "code_challenge_method" => "S256"})
       when is_binary(challenge) and challenge != "" do
    :ok
  end

  defp check_pkce(_params), do: {:error, :invalid_pkce}

  defp check_state(%{"state" => state}) when is_binary(state) and state != "", do: :ok
  defp check_state(_params), do: {:error, :missing_state}

  defp check_redirect_uri(metadata, redirect_uri) do
    if Client.redirect_uri_allowed?(metadata, redirect_uri) do
      :ok
    else
      {:error, :invalid_redirect_uri}
    end
  end

  defp check_declared_scope(metadata, scope) do
    if Client.scopes_declared?(metadata, scope) do
      :ok
    else
      {:error, :invalid_scope}
    end
  end

  # A login_hint is not trusted to name an account that exists, only to name
  # one the user then has to authenticate as.
  defp check_login_hint(nil), do: :ok

  defp check_login_hint(hint) when is_binary(hint) do
    case Accounts.repo_did(hint) do
      {:ok, _did} -> :ok
      {:error, _reason} -> {:error, :invalid_login_hint}
    end
  end

  defp check_login_hint(_hint), do: {:error, :invalid_login_hint}

  defp load_request(request_uri) do
    case Repo.get_by(Request, request_uri_hash: Request.hash(request_uri)) do
      nil -> {:error, :invalid_request_uri}
      row -> {:ok, row}
    end
  end

  defp check_client(%{client_id: client_id}, client_id, _reason), do: :ok
  defp check_client(_row, _client_id, reason), do: {:error, reason}

  defp check_request_fresh(%Request{did: nil, expires_at: expires_at}) do
    if DateTime.before?(expires_at, DateTime.utc_now()) do
      {:error, :request_expired}
    else
      :ok
    end
  end

  defp check_request_fresh(_row), do: {:error, :request_already_used}

  defp check_hint(%Request{login_hint: nil}, _user), do: :ok

  defp check_hint(%Request{login_hint: hint}, %User{did: did}) do
    case Accounts.repo_did(hint) do
      {:ok, ^did} -> :ok
      _other -> {:error, :login_hint_mismatch}
    end
  end

  defp load_code(code) do
    case Repo.get_by(Request, code_hash: Request.hash(code)) do
      %Request{did: did, code_expires_at: expires_at} = row when is_binary(did) ->
        if is_nil(expires_at) or DateTime.before?(expires_at, DateTime.utc_now()) do
          {:error, :invalid_grant}
        else
          {:ok, row}
        end

      _other ->
        {:error, :invalid_grant}
    end
  end

  # RFC 7636 section 4.6: the verifier hashes to the challenge. Compared in
  # constant time because the challenge is a secret shared with the client.
  defp check_pkce(%Request{code_challenge: challenge}, verifier) do
    computed = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

    if byte_size(computed) == byte_size(challenge) and
         Plug.Crypto.secure_compare(computed, challenge) do
      :ok
    else
      {:error, :invalid_code_verifier}
    end
  end

  defp check_code_redirect(%Request{redirect_uri: redirect_uri}, redirect_uri), do: :ok
  defp check_code_redirect(_row, _redirect_uri), do: {:error, :invalid_grant}

  # The token request must present a proof from the key the request was pushed
  # with: without this, a proof captured from one client could be replayed
  # against another client's pushed request and bind that session to it.
  defp check_jkt(%{dpop_jkt: jkt}, jkt), do: :ok
  defp check_jkt(_row, _jkt), do: {:error, :invalid_dpop_proof}

  defp check_client_auth_jkt(%{client_auth_jkt: jkt}, jkt), do: :ok
  defp check_client_auth_jkt(_row, _jkt), do: {:error, :invalid_grant}

  defp spend_code(row) do
    {count, _} =
      from(r in Request, where: r.id == ^row.id and is_nil(r.used_at))
      |> Repo.update_all(set: [used_at: now()])

    count == 1
  end

  defp load_refresh(token) do
    case Repo.get_by(Token, token_hash: Token.hash(token)) do
      %Token{kind: "refresh", revoked: false} = row ->
        if DateTime.before?(row.expires_at, DateTime.utc_now()) do
          {:error, :invalid_grant}
        else
          {:ok, row}
        end

      _other ->
        {:error, :invalid_grant}
    end
  end

  defp spend_refresh(row) do
    {count, _} =
      from(t in Token, where: t.id == ^row.id and t.revoked == false and is_nil(t.used_at))
      |> Repo.update_all(set: [used_at: now()])

    if count == 1 do
      true
    else
      # A refresh token that is already spent or revoked, presented again, means
      # two parties hold it. The session goes.
      _ = revoke_where(row.session_id)
      false
    end
  end

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)

  defp random(bytes), do: Base.url_encode64(:crypto.strong_rand_bytes(bytes), padding: false)
end
