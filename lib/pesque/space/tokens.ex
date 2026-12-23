defmodule Pesque.Space.Tokens do
  @moduledoc """
  JWT issuance and verification for ATProto Spaces federated sync:

  - `atproto-space-delegation+jwt`: single-use delegation token signed by the
    space owner's `#atproto` key to authorize syncer registration or delegation.
  - `atproto-space-credential+jwt`: short-lived sync credential bound via
    `cnf.kid` (P-256 `did:key`) for RFC 9421 Proof-of-Possession requests and
    optional HPKE `enc` metadata.
  - `atproto-client-attestation+jwt`: OAuth client identity assertion for
    cross-PDS `allowedApps` checks.
  """

  alias Pesque.Accounts
  alias Pesque.Base58
  alias Pesque.Crypto.P256
  alias Pesque.DidResolver
  alias Pesque.Keys
  alias Pesque.OAuth.JtiCache
  alias Pesque.OAuth.Jwt
  alias Pesque.Secp256k1
  alias Pesque.Space.Uri

  @delegation_typ "atproto-space-delegation+jwt"
  @credential_typ "atproto-space-credential+jwt"
  @attestation_typ "atproto-client-attestation+jwt"

  @default_delegation_ttl 60
  @max_delegation_ttl 300
  @default_credential_ttl 600
  @max_credential_ttl 3_600
  @default_attestation_ttl 60
  @max_attestation_ttl 300
  @clock_skew 5
  @max_jti_bytes 256

  @doc "Returns the canonical PDS audience identifier for a space host DID."
  @spec space_host_aud(String.t()) :: String.t()
  def space_host_aud(space_did) when is_binary(space_did), do: space_did <> "#atproto_pds"

  # ---------------------------------------------------------------------------
  # atproto-space-delegation+jwt
  # ---------------------------------------------------------------------------

  @doc """
  Issues an `atproto-space-delegation+jwt` signed by `owner_did`'s `#atproto` key.
  """
  @spec issue_delegation(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def issue_delegation(owner_did, space_uri, aud, opts \\ [])
      when is_binary(owner_did) and is_binary(space_uri) and is_binary(aud) do
    with {:ok, %Uri{space_did: ^owner_did}} <- Uri.parse_space(space_uri),
         {:ok, {alg, priv}} <- resolve_signing_key(owner_did, opts) do
      now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

      ttl =
        opts |> Keyword.get(:ttl, @default_delegation_ttl) |> min(@max_delegation_ttl) |> max(1)

      jti = Keyword.get_lazy(opts, :jti, &random_jti/0)

      header = %{"typ" => @delegation_typ, "alg" => alg, "kid" => "#atproto"}

      claims =
        %{
          "iss" => owner_did,
          "sub" => space_uri,
          "aud" => aud,
          "iat" => now,
          "exp" => now + ttl,
          "jti" => jti
        }
        |> maybe_put("role", opts[:role])
        |> maybe_put("scope", opts[:scope])

      {:ok, sign_jwt(header, claims, alg, priv)}
    else
      {:ok, %Uri{}} -> {:error, :bad_jwt_iss}
      {:error, _} = err -> err
    end
  end

  @doc """
  Verifies an `atproto-space-delegation+jwt` against `expected_aud` and
  enforces single-use `jti` replay protection via `Pesque.OAuth.JtiCache`.
  """
  @spec verify_delegation(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify_delegation(token, expected_aud, opts \\ [])
      when is_binary(token) and is_binary(expected_aud) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

    with {:ok, header, claims, input, signature} <- decode_jwt(token, :invalid_delegation_token),
         :ok <- check_typ(header, @delegation_typ, :invalid_delegation_token),
         {:ok, alg} <- check_atproto_alg(header, :invalid_delegation_token),
         :ok <- check_audience(claims, expected_aud, :bad_jwt_audience),
         {:ok, iss} <- require_string(claims, "iss", :bad_jwt_iss),
         {:ok, sub} <- require_string(claims, "sub", :invalid_delegation_token),
         {:ok, %Uri{space_did: space_did} = ref} <-
           parse_space_sub(sub, :invalid_delegation_token),
         :ok <- if(iss == space_did, do: :ok, else: {:error, :bad_jwt_iss}),
         {:ok, jti} <- check_jti(claims, :invalid_delegation_token),
         {:ok, exp} <- check_times(claims, now, @max_delegation_ttl, :invalid_delegation_token),
         {:ok, pub_spec} <- resolve_atproto_key(iss, opts),
         :ok <- verify_signature(input, signature, alg, pub_spec, :invalid_delegation_token),
         :ok <- check_delegation_replay(iss, jti, exp, now, opts) do
      {:ok,
       %{
         iss: iss,
         sub: sub,
         space_ref: ref,
         aud: expected_aud,
         jti: jti,
         exp: exp,
         role: claims["role"],
         scope: claims["scope"],
         claims: claims
       }}
    end
  end

  # ---------------------------------------------------------------------------
  # atproto-space-credential+jwt
  # ---------------------------------------------------------------------------

  @doc """
  Issues an `atproto-space-credential+jwt` bound to `cnf_kid` (a P-256 `did:key`).
  """
  @spec issue_credential(String.t(), String.t(), keyword()) ::
          {:ok, %{token: String.t(), jti: String.t(), exp: integer()}} | {:error, term()}
  def issue_credential(space_did, space_uri, opts)
      when is_binary(space_did) and is_binary(space_uri) and is_list(opts) do
    cnf_kid = Keyword.get(opts, :cnf_kid)

    with {:ok, %Uri{space_did: ^space_did}} <- Uri.parse_space(space_uri),
         true <- is_binary(cnf_kid),
         {:ok, _pub} <- P256.from_did_key(cnf_kid),
         {:ok, {alg, priv}} <- resolve_signing_key(space_did, opts) do
      now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

      ttl =
        opts |> Keyword.get(:ttl, @default_credential_ttl) |> min(@max_credential_ttl) |> max(1)

      jti = Keyword.get_lazy(opts, :jti, &random_jti/0)
      exp = now + ttl

      header = %{"typ" => @credential_typ, "alg" => alg, "kid" => "#atproto"}

      claims =
        %{
          "iss" => space_did,
          "sub" => space_uri,
          "iat" => now,
          "exp" => exp,
          "jti" => jti,
          "cnf" => %{"kid" => cnf_kid}
        }
        |> maybe_put("aud", opts[:aud])
        |> maybe_put("peer", opts[:peer_did])
        |> maybe_put("hpke_enc", encode_hpke_enc(opts[:hpke_enc]))

      {:ok, %{token: sign_jwt(header, claims, alg, priv), jti: jti, exp: exp}}
    else
      {:ok, %Uri{}} -> {:error, :bad_jwt_iss}
      false -> {:error, :invalid_credential}
      {:error, :invalid_key} -> {:error, :invalid_credential}
      {:error, _} = err -> err
    end
  end

  @doc """
  Verifies an `atproto-space-credential+jwt` and returns its parsed claims,
  including the decoded 33-byte compressed P-256 confirmation key (`cnf_pub`).
  """
  @spec verify_credential(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify_credential(token, opts \\ []) when is_binary(token) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

    with {:ok, header, claims, input, signature} <- decode_jwt(token, :invalid_credential),
         :ok <- check_typ(header, @credential_typ, :invalid_credential),
         {:ok, alg} <- check_atproto_alg(header, :invalid_credential),
         {:ok, iss} <- require_string(claims, "iss", :invalid_credential),
         {:ok, sub} <- require_string(claims, "sub", :invalid_credential),
         {:ok, %Uri{space_did: space_did} = ref} <- parse_space_sub(sub, :invalid_credential),
         :ok <- if(iss == space_did, do: :ok, else: {:error, :invalid_credential}),
         :ok <- maybe_check_audience(claims, opts[:expected_aud]),
         {:ok, jti} <- check_jti(claims, :invalid_credential),
         {:ok, exp} <- check_times(claims, now, @max_credential_ttl, :invalid_credential),
         {:ok, cnf_kid, cnf_pub} <- extract_cnf(claims),
         :ok <- check_revoked(jti, opts[:revoked?]),
         {:ok, pub_spec} <- resolve_atproto_key(iss, opts),
         :ok <- verify_signature(input, signature, alg, pub_spec, :invalid_credential) do
      {:ok,
       %{
         iss: iss,
         sub: sub,
         space_ref: ref,
         jti: jti,
         exp: exp,
         cnf_kid: cnf_kid,
         cnf_pub: cnf_pub,
         peer_did: claims["peer"] || claims["aud"],
         hpke_enc: decode_hpke_enc(claims["hpke_enc"]),
         claims: claims
       }}
    end
  end

  # ---------------------------------------------------------------------------
  # atproto-client-attestation+jwt
  # ---------------------------------------------------------------------------

  @doc """
  Issues an `atproto-client-attestation+jwt` signed with the client's P-256 key.
  """
  @spec issue_client_attestation(String.t(), String.t(), binary(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def issue_client_attestation(client_id, aud, priv_p256, opts \\ [])
      when is_binary(client_id) and is_binary(aud) and byte_size(priv_p256) == 32 do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

    ttl =
      opts |> Keyword.get(:ttl, @default_attestation_ttl) |> min(@max_attestation_ttl) |> max(1)

    jti = Keyword.get_lazy(opts, :jti, &random_jti/0)

    header =
      %{"typ" => @attestation_typ, "alg" => "ES256"}
      |> maybe_put("jwk", opts[:jwk])

    claims = %{
      "iss" => client_id,
      "sub" => client_id,
      "aud" => aud,
      "iat" => now,
      "exp" => now + ttl,
      "jti" => jti
    }

    {:ok, sign_jwt(header, claims, "ES256", priv_p256)}
  end

  @doc """
  Verifies an `atproto-client-attestation+jwt` against `expected_aud`.
  """
  @spec verify_client_attestation(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def verify_client_attestation(token, expected_aud, opts \\ [])
      when is_binary(token) and is_binary(expected_aud) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

    with {:ok, header, claims, input, signature} <- decode_jwt(token, :invalid_credential),
         :ok <- check_typ(header, @attestation_typ, :invalid_credential),
         :ok <- check_no_kid(header),
         "ES256" <- Map.get(header, "alg"),
         :ok <- check_audience(claims, expected_aud, :bad_jwt_audience),
         {:ok, iss} <- require_string(claims, "iss", :invalid_credential),
         {:ok, sub} <- require_string(claims, "sub", :invalid_credential),
         :ok <- if(iss == sub, do: :ok, else: {:error, :invalid_credential}),
         {:ok, jti} <- check_jti(claims, :invalid_credential),
         {:ok, exp} <- check_times(claims, now, @max_attestation_ttl, :invalid_credential),
         {:ok, pub_p256} <- resolve_client_key(iss, header, opts),
         :ok <-
           verify_signature(input, signature, "ES256", {:es256, pub_p256}, :invalid_credential),
         :ok <- check_attestation_replay(iss, jti, exp, now, opts) do
      {:ok, %{client_id: iss, aud: expected_aud, jti: jti, exp: exp, claims: claims}}
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_credential}
    end
  end

  # ---------------------------------------------------------------------------
  # DID Key Resolution Helpers
  # ---------------------------------------------------------------------------

  @doc """
  Resolves the `#atproto` verification key for `did`. Checks local Pesque accounts
  first so local-PDS flows avoid external PLC lookups, then falls back to
  `Pesque.DidResolver.resolve/1`.
  """
  @spec resolve_atproto_key(String.t(), keyword()) ::
          {:ok, {:es256k, binary()} | {:es256, binary()}} | {:error, term()}
  def resolve_atproto_key(did, opts \\ []) when is_binary(did) do
    case opts[:key_resolver] do
      fun when is_function(fun, 1) ->
        fun.(did)

      _ ->
        case Accounts.get_user(did) do
          %{did: ^did} ->
            case Keys.ensure(did) do
              {:ok, %{pub: pub}} -> {:ok, {:es256k, pub}}
              {:error, _} -> {:error, :key_unavailable}
            end

          nil ->
            with {:ok, doc} <- DidResolver.resolve(did) do
              extract_did_key(doc, "#atproto")
            end
        end
    end
  end

  @doc """
  Resolves the `#atproto_kem` P-256 public key (33-byte compressed) for `did`.
  """
  @spec resolve_kem_key(String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def resolve_kem_key(did, opts \\ []) when is_binary(did) do
    case opts[:kem_resolver] do
      fun when is_function(fun, 1) ->
        fun.(did)

      _ ->
        case Accounts.get_user(did) do
          %{did: ^did} ->
            case Keys.ensure_kem(did) do
              {:ok, %{pub: pub}} -> {:ok, pub}
              {:error, _} -> {:error, :key_unavailable}
            end

          nil ->
            with {:ok, doc} <- DidResolver.resolve(did),
                 {:ok, {:es256, pub}} <- extract_did_key(doc, "#atproto_kem") do
              {:ok, pub}
            else
              {:ok, _} -> {:error, :unsupported_key}
              {:error, _} = err -> err
            end
        end
    end
  end

  @doc "Resolves the PDS service endpoint URL from a DID document (or local host)."
  @spec resolve_pds_endpoint(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def resolve_pds_endpoint(did, opts \\ []) when is_binary(did) do
    case opts[:pds_resolver] do
      fun when is_function(fun, 1) ->
        fun.(did)

      _ ->
        if Accounts.get_user(did) do
          {:ok, Application.get_env(:pesque, :pds_origin) || PesqueWeb.Endpoint.url()}
        else
          with {:ok, doc} <- DidResolver.resolve(did),
               %{"serviceEndpoint" => endpoint} when is_binary(endpoint) <-
                 find_pds_service(doc) do
            {:ok, endpoint}
          else
            {:error, _} = err -> err
            _ -> {:error, :pds_endpoint_missing}
          end
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Internal Helpers
  # ---------------------------------------------------------------------------

  defp resolve_signing_key(did, opts) do
    case opts[:key] do
      {:es256k, priv} when byte_size(priv) == 32 ->
        {:ok, {"ES256K", priv}}

      {:es256, priv} when byte_size(priv) == 32 ->
        {:ok, {"ES256", priv}}

      nil ->
        case Keys.ensure(did) do
          {:ok, %{priv: priv}} -> {:ok, {"ES256K", priv}}
          {:error, _} -> {:error, :key_unavailable}
        end

      _ ->
        {:error, :key_unavailable}
    end
  end

  defp sign_jwt(header, claims, "ES256K", priv) do
    input = b64url(JSON.encode!(header)) <> "." <> b64url(JSON.encode!(claims))
    input <> "." <> b64url(Secp256k1.sign(priv, input))
  end

  defp sign_jwt(header, claims, "ES256", priv) do
    input = b64url(JSON.encode!(header)) <> "." <> b64url(JSON.encode!(claims))
    input <> "." <> b64url(P256.sign(priv, input))
  end

  defp decode_jwt(token, err_reason) do
    case Jwt.decode(token) do
      {:ok, header, claims, input, signature} -> {:ok, header, claims, input, signature}
      {:error, _} -> {:error, err_reason}
    end
  end

  defp check_typ(%{"typ" => typ}, typ, _err), do: :ok
  defp check_typ(_, _, err), do: {:error, err}

  defp check_atproto_alg(%{"alg" => alg}, _err) when alg in ["ES256K", "ES256"], do: {:ok, alg}
  defp check_atproto_alg(_, err), do: {:error, err}

  defp check_no_kid(%{"kid" => _}), do: {:error, :invalid_credential}
  defp check_no_kid(_), do: :ok

  defp check_audience(%{"aud" => aud}, expected, _err) when aud == expected, do: :ok
  defp check_audience(_, _, err), do: {:error, err}

  defp maybe_check_audience(_claims, nil), do: :ok

  defp maybe_check_audience(claims, expected),
    do: check_audience(claims, expected, :bad_jwt_audience)

  defp require_string(map, key, err) do
    case Map.get(map, key) do
      val when is_binary(val) and val != "" -> {:ok, val}
      _ -> {:error, err}
    end
  end

  defp parse_space_sub(sub, err) do
    case Uri.parse_space(sub) do
      {:ok, ref} -> {:ok, ref}
      {:error, _} -> {:error, err}
    end
  end

  defp check_jti(%{"jti" => jti}, _err)
       when is_binary(jti) and jti != "" and byte_size(jti) <= @max_jti_bytes,
       do: {:ok, jti}

  defp check_jti(_, err), do: {:error, err}

  defp check_times(%{"iat" => iat, "exp" => exp}, now, max_ttl, err)
       when is_integer(iat) and is_integer(exp) do
    cond do
      iat > now + @clock_skew -> {:error, err}
      exp <= now - @clock_skew -> {:error, err}
      exp - iat > max_ttl -> {:error, err}
      true -> {:ok, exp}
    end
  end

  defp check_times(_, _, _, err), do: {:error, err}

  defp extract_cnf(%{"cnf" => %{"kid" => kid}}) when is_binary(kid) do
    case P256.from_did_key(kid) do
      {:ok, pub} -> {:ok, kid, pub}
      {:error, _} -> {:error, :invalid_credential}
    end
  end

  defp extract_cnf(_), do: {:error, :invalid_credential}

  defp check_revoked(_jti, nil), do: :ok

  defp check_revoked(jti, fun) when is_function(fun, 1) do
    if fun.(jti), do: {:error, :credential_revoked}, else: :ok
  end

  defp verify_signature(input, sig, "ES256K", {:es256k, pub}, err) when byte_size(sig) == 64 do
    valid? =
      try do
        :crypto.verify(:ecdsa, :sha256, input, Secp256k1.raw_to_der(sig), [pub, :secp256k1])
      rescue
        _ -> false
      end

    if valid?, do: :ok, else: {:error, err}
  end

  defp verify_signature(input, sig, "ES256", {:es256, pub}, err) when byte_size(sig) == 64 do
    if P256.verify(pub, input, sig), do: :ok, else: {:error, err}
  end

  defp verify_signature(_, _, _, _, err), do: {:error, err}

  defp check_delegation_replay(iss, jti, exp, now, opts) do
    if Keyword.get(opts, :check_replay, true) do
      ttl = max(exp - now + @clock_skew, 60)

      case JtiCache.check_and_put({:space_delegation, iss}, jti, ttl) do
        :ok -> :ok
        {:error, :replayed_jti} -> {:error, :jwt_replayed}
        {:error, _} -> {:error, :invalid_delegation_token}
      end
    else
      :ok
    end
  end

  defp check_attestation_replay(iss, jti, exp, now, opts) do
    if Keyword.get(opts, :check_replay, true) do
      ttl = max(exp - now + @clock_skew, 60)

      case JtiCache.check_and_put({:space_client_attestation, iss}, jti, ttl) do
        :ok -> :ok
        {:error, :replayed_jti} -> {:error, :jwt_replayed}
        {:error, _} -> {:error, :invalid_credential}
      end
    else
      :ok
    end
  end

  defp resolve_client_key(client_id, header, opts) do
    case opts[:key_resolver] do
      fun when is_function(fun, 1) ->
        fun.(client_id)

      _ ->
        case header do
          %{"jwk" => jwk} when is_map(jwk) -> jwk_to_p256_pub(jwk)
          _ -> {:error, :invalid_credential}
        end
    end
  end

  defp jwk_to_p256_pub(%{"kty" => "EC", "crv" => "P-256", "x" => x, "y" => y})
       when is_binary(x) and is_binary(y) do
    with {:ok, xb} when byte_size(xb) == 32 <- Base.url_decode64(x, padding: false),
         {:ok, yb} when byte_size(yb) == 32 <- Base.url_decode64(y, padding: false) do
      {:ok, P256.compress(<<4, xb::binary-32, yb::binary-32>>)}
    else
      _ -> {:error, :invalid_credential}
    end
  end

  defp jwk_to_p256_pub(_), do: {:error, :invalid_credential}

  defp extract_did_key(%{"verificationMethod" => methods}, fragment) when is_list(methods) do
    case Enum.find(methods, fn
           %{"id" => id} when is_binary(id) -> String.ends_with?(id, fragment)
           _ -> false
         end) do
      %{"publicKeyMultibase" => multibase} when is_binary(multibase) ->
        decode_multibase_key(multibase)

      _ ->
        {:error, :key_not_found}
    end
  end

  defp extract_did_key(_, _), do: {:error, :key_not_found}

  defp decode_multibase_key("did:key:" <> rest), do: decode_multibase_key(rest)

  defp decode_multibase_key(<<?z, encoded::binary>>) do
    bytes = Base58.decode!(encoded)

    case bytes do
      <<0xE7, 0x01, key::binary-33>> -> {:ok, {:es256k, key}}
      <<0x80, 0x24, key::binary-33>> -> {:ok, {:es256, key}}
      <<4, _::binary-64>> = unc -> {:ok, {:es256k, Secp256k1.compress(unc)}}
      _ -> {:error, :unsupported_key}
    end
  rescue
    _ -> {:error, :unsupported_key}
  end

  defp decode_multibase_key(_), do: {:error, :unsupported_key}

  defp find_pds_service(%{"service" => services}) when is_list(services) do
    Enum.find(services, fn
      %{"id" => id} when is_binary(id) -> String.ends_with?(id, "#atproto_pds")
      %{"type" => "AtprotoPersonalDataServer"} -> true
      _ -> false
    end)
  end

  defp find_pds_service(_), do: nil

  defp encode_hpke_enc(nil), do: nil
  defp encode_hpke_enc(bin) when is_binary(bin), do: Base.url_encode64(bin, padding: false)

  defp decode_hpke_enc(nil), do: nil

  defp decode_hpke_enc(str) when is_binary(str) do
    case Base.url_decode64(str, padding: false) do
      {:ok, bin} -> bin
      :error -> nil
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp random_jti, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  defp b64url(bin), do: Base.url_encode64(bin, padding: false)
end
