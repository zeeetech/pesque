defmodule PesqueWeb.Plugs.SpaceAuth do
  @moduledoc """
  Authenticates the ATProto Spaces surface for the three credential kinds it
  accepts, chosen per route through the `:mode` option:

    * `:oauth_only` — a DPoP-verified OAuth access token for an account this
      server hosts, exactly what `PesqueWeb.Plugs.Auth` enforces for
      `:space_oauth`. Used by the space lifecycle and writer-managed actions.
    * `:oauth_or_credential` — either the same OAuth token, or an
      `Atproto-Space-Credential` JWT paired with an RFC 9421 HTTP message
      signature proving possession of the credential's confirmation key.
    * `:federated_or_oauth` — the credential kind, a single-use
      `atproto-space-delegation+jwt` in the `Authorization` header, a
      DPoP-verified OAuth token, or (on `authorizeSpaceSync` only) a
      body-carried delegation token left for the domain to verify.

  A successful credential request assigns `:did`, `:grants` (always `[]`),
  `:client_id`, `:auth_kind` and `:space_credential`, so the domain sees the
  same shape it sees for OAuth. A delegation token assigns
  `:space_delegation` the same way. The body-delegation case assigns no
  identity at all: `authorize_space_sync/2` verifies the token itself.
  """

  import Plug.Conn

  alias Pesque.Crypto.HttpSig
  alias Pesque.Space.{Store, Tokens, Uri}
  alias PesqueWeb.Plugs.Auth
  alias PesqueWeb.Xrpc
  alias PesqueWeb.Xrpc.Errors

  @credential_prefix "Atproto-Space-Credential "
  @dpop_prefix "DPoP "
  @bearer_prefix "Bearer "

  def init(opts) do
    %{
      mode: Keyword.fetch!(opts, :mode),
      allow_body_delegation: Keyword.get(opts, :allow_body_delegation, false)
    }
  end

  def call(conn, %{mode: :oauth_only}), do: oauth(conn)

  def call(conn, %{mode: :oauth_or_credential}) do
    case authorization(conn) do
      {:credential, token} -> credential(conn, token)
      _other -> oauth(conn)
    end
  end

  def call(conn, %{mode: :federated_or_oauth} = opts) do
    case authorization(conn) do
      {:credential, token} ->
        credential(conn, token)

      {:dpop, _token} ->
        oauth(conn)

      {:bearer, token} ->
        delegation(conn, token)

      :none ->
        if opts.allow_body_delegation and body_delegation?(conn) do
          conn
          |> assign(:did, nil)
          |> assign(:grants, [])
          |> assign(:client_id, nil)
          |> assign(:auth_kind, nil)
        else
          oauth(conn)
        end

      :other ->
        oauth(conn)
    end
  end

  defp oauth(conn), do: Auth.call(conn, Auth.init(require: :space_oauth))

  defp authorization(conn) do
    case get_req_header(conn, "authorization") do
      [@credential_prefix <> token] when token != "" -> {:credential, token}
      [@dpop_prefix <> token] when token != "" -> {:dpop, token}
      [@bearer_prefix <> token] when token != "" -> {:bearer, token}
      [] -> :none
      _ -> :other
    end
  end

  defp body_delegation?(conn) do
    case Map.get(conn.params, "delegationToken") do
      token when is_binary(token) and token != "" -> true
      _ -> false
    end
  end

  # ---------------------------------------------------------------------------
  # Atproto-Space-Credential
  # ---------------------------------------------------------------------------

  defp credential(conn, token) do
    case verify_credential(conn, token) do
      {:ok, conn} -> conn
      {:error, reason} -> refuse(conn, reason)
    end
  end

  defp verify_credential(conn, token) do
    with {:ok, verified} <-
           Tokens.verify_credential(token, revoked?: &Store.credential_revoked?/1),
         :ok <- match_space(conn, verified),
         {:ok, sig_input, sig_header} <- signature_headers(conn),
         :ok <- verify_signature(conn, sig_input, sig_header, verified),
         {:ok, client_id} <- client_attestation(conn, verified) do
      {:ok,
       conn
       |> assign(:did, verified.peer_did)
       |> assign(:grants, [])
       |> assign(:client_id, client_id)
       |> assign(:auth_kind, :space_credential)
       |> assign(:space_credential, verified)}
    end
  end

  defp match_space(conn, verified) do
    case Map.fetch(conn.params, "space") do
      {:ok, space} ->
        case Uri.parse_space(space) do
          {:ok, ref} when ref == verified.space_ref -> :ok
          _ -> {:error, :bad_space_audience}
        end

      :error ->
        :ok
    end
  end

  defp signature_headers(conn) do
    with [sig_input | _] <- get_req_header(conn, "signature-input"),
         [sig_header | _] <- get_req_header(conn, "signature") do
      {:ok, sig_input, sig_header}
    else
      _ -> {:error, :bad_space_signature}
    end
  end

  defp verify_signature(conn, sig_input, sig_header, verified) do
    message = %{
      method: conn.method,
      scheme: to_string(conn.scheme),
      authority: authority_from_conn(conn),
      path: conn.request_path,
      query: conn.query_string,
      headers: conn.req_headers
    }

    key_resolver = fn %{alg: alg} -> resolve_key(alg, verified) end

    case HttpSig.verify(sig_input, sig_header, message, key_resolver,
           required_components: ["@method", "@path"]
         ) do
      {:ok, _verified} -> :ok
      {:error, :credential_revoked} -> {:error, :credential_revoked}
      {:error, _reason} -> {:error, :bad_space_signature}
    end
  end

  defp resolve_key("es256", verified), do: {:ok, {:es256, verified.cnf_pub}}

  defp resolve_key("hmac-sha256", verified) do
    case Store.get_sync_credential(verified.jti) do
      {:ok, %{revoked_at: nil, mac_key: mac_key}} -> {:ok, {:hmac_sha256, mac_key}}
      {:ok, _credential} -> {:error, :credential_revoked}
      {:error, _reason} -> {:error, :invalid_credential}
    end
  end

  defp resolve_key(_alg, _verified), do: {:error, :bad_space_signature}

  defp client_attestation(conn, verified) do
    case get_req_header(conn, "atproto-client-attestation") do
      [] ->
        {:ok, nil}

      [attestation | _] ->
        aud = Tokens.space_host_aud(verified.space_ref.space_did)

        case Tokens.verify_client_attestation(attestation, aud) do
          {:ok, %{client_id: client_id}} -> {:ok, client_id}
          {:error, _reason} -> {:error, :invalid_credential}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Atproto-Space-Delegation
  # ---------------------------------------------------------------------------

  defp delegation(conn, token) do
    case verify_delegation(conn, token) do
      {:ok, conn} -> conn
      {:error, reason} -> refuse(conn, reason)
    end
  end

  defp verify_delegation(conn, token) do
    with {:ok, ref} <- space_ref(conn),
         {:ok, verified} <- Tokens.verify_delegation(token, Tokens.space_host_aud(ref.space_did)),
         :ok <- same_space(verified.space_ref, ref) do
      {:ok,
       conn
       |> assign(:did, verified.iss)
       |> assign(:grants, [])
       |> assign(:client_id, nil)
       |> assign(:auth_kind, :space_delegation)
       |> assign(:space_delegation, verified)}
    end
  end

  defp space_ref(conn) do
    case Map.get(conn.params, "space") do
      space when is_binary(space) -> Uri.parse_space(space)
      _ -> {:error, :invalid_space_uri}
    end
  end

  defp same_space(verified, expected) do
    if verified == expected, do: :ok, else: {:error, :bad_space_audience}
  end

  # ---------------------------------------------------------------------------
  # Refusals
  # ---------------------------------------------------------------------------

  defp refuse(conn, reason) do
    conn
    |> put_challenge(reason)
    |> Xrpc.error(reason)
  end

  defp put_challenge(conn, reason) do
    case challenge(reason) do
      nil -> conn
      challenge -> put_resp_header(conn, "www-authenticate", challenge)
    end
  end

  # Not every reason this plug can answer has a challenge; a reason without one
  # is still refused with its own XRPC body.
  defp challenge(reason) do
    Errors.to_challenge(reason)
  rescue
    FunctionClauseError -> nil
  end

  defp authority_from_conn(conn) do
    case get_req_header(conn, "host") do
      [host | _] when host != "" -> host
      _ -> host_and_port(conn)
    end
  end

  defp host_and_port(conn) do
    if default_port?(conn) do
      conn.host
    else
      conn.host <> ":" <> Integer.to_string(conn.port)
    end
  end

  defp default_port?(%{scheme: :https, port: 443}), do: true
  defp default_port?(%{scheme: :http, port: 80}), do: true
  defp default_port?(_conn), do: false
end
