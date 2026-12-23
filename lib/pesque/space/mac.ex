defmodule Pesque.Space.Mac do
  @moduledoc """
  HPKE Export-Only MAC derivation (`info = "atproto-mac"`, `L = 32`) and
  RFC 9421 `Atproto-Space-Commit` / `Atproto-Space-Record` response MAC
  generation and verification for ATProto Spaces federated sync.
  """

  alias Pesque.Crypto.HPKE
  alias Pesque.Crypto.HttpSig
  alias Pesque.Crypto.P256
  alias Pesque.CBOR
  alias Pesque.Space.Tokens

  @hpke_info "atproto-mac"
  @hpke_context ""
  @mac_key_len 32

  @commit_tag "atproto-space-commit"
  @record_tag "atproto-space-record"
  @commit_header "atproto-space-commit"
  @record_header "atproto-space-record"

  @doc """
  Derives a 32-byte MAC key and encapsulated ephemeral public key (`enc`) for
  `recipient` (a 33-byte compressed P-256 key, 65-byte uncompressed key, or
  P-256 `did:key`).
  """
  @spec derive_sender_key(binary() | String.t(), keyword()) ::
          {:ok,
           %{
             enc: binary(),
             enc_compressed: binary(),
             enc_did_key: String.t(),
             mac_key: binary()
           }}
          | {:error, term()}
  def derive_sender_key(recipient, opts \\ []) do
    with {:ok, recipient_pub} <- normalize_recipient_pub(recipient),
         {:ok, enc65, mac_key} <-
           HPKE.send_export_base(recipient_pub, @hpke_info, @hpke_context, @mac_key_len, opts) do
      enc33 = P256.compress(enc65)

      {:ok,
       %{
         enc: enc65,
         enc_compressed: enc33,
         enc_did_key: P256.did_key(enc33),
         mac_key: mac_key
       }}
    end
  end

  @doc """
  Recovers the 32-byte MAC key on the recipient side from `enc` (a P-256
  `did:key`, 33-byte compressed point, or 65-byte uncompressed point) and
  `recipient_priv` (32-byte P-256 scalar).
  """
  @spec derive_receiver_key(binary() | String.t(), binary()) ::
          {:ok, binary()} | {:error, term()}
  def derive_receiver_key(enc, recipient_priv) when byte_size(recipient_priv) == 32 do
    with {:ok, enc65} <- normalize_enc(enc) do
      HPKE.receive_export_base(enc65, recipient_priv, @hpke_info, @hpke_context, @mac_key_len)
    end
  end

  def derive_receiver_key(_, _), do: {:error, :invalid_space_mac}

  @doc "Computes an HMAC-SHA256 tag over a canonical DAG-CBOR envelope map."
  @spec sign_envelope(map(), binary()) :: binary()
  def sign_envelope(envelope, mac_key) when is_map(envelope) and byte_size(mac_key) == 32 do
    :crypto.mac(:hmac, :sha256, mac_key, CBOR.encode(envelope))
  end

  @doc "Verifies an HMAC-SHA256 tag over a canonical DAG-CBOR envelope map."
  @spec verify_envelope(map(), binary(), binary()) :: :ok | {:error, :invalid_space_mac}
  def verify_envelope(envelope, mac_key, mac)
      when is_map(envelope) and byte_size(mac_key) == 32 and byte_size(mac) == 32 do
    expected = sign_envelope(envelope, mac_key)
    if :crypto.hash_equals(expected, mac), do: :ok, else: {:error, :invalid_space_mac}
  end

  def verify_envelope(_, _, _), do: {:error, :invalid_space_mac}

  @doc """
  Extracts the requested signature label and recipient keyid from an inbound
  `Accept-Signature` header for commit or record MAC responses.
  """
  @spec parse_accept_signature(String.t()) ::
          {:ok, %{label: String.t(), keyid: String.t() | nil, components: list(), params: map()}}
          | {:error, :invalid_space_mac}
  def parse_accept_signature(header) when is_binary(header) do
    case HttpSig.parse_accept_signature(header) do
      {:ok, [first | _]} ->
        {:ok,
         %{
           label: first.label,
           keyid: Map.get(first.params, "keyid"),
           components: first.components,
           params: first.params
         }}

      _ ->
        {:error, :invalid_space_mac}
    end
  end

  def parse_accept_signature(_), do: {:error, :invalid_space_mac}

  @doc """
  Signs an `Atproto-Space-Commit` RFC 9421 MAC header set.

  `commit_fields` keys: `:space`, `:repo`, `:rev`, `:cid`, and optional `:space_rev`.
  `target` is either an `Accept-Signature` header string, a recipient P-256
  `did:key`/public key, or a map `%{label, keyid}` from `parse_accept_signature/1`.
  """
  @spec sign_commit_headers(map(), String.t() | binary() | map(), keyword()) ::
          {:ok, %{String.t() => String.t()}} | {:error, term()}
  def sign_commit_headers(commit_fields, target, opts \\ []) when is_map(commit_fields) do
    dict =
      [
        {"space", commit_fields.space},
        {"repo", commit_fields.repo},
        {"rev", commit_fields.rev},
        {"cid", commit_fields.cid}
      ]
      |> maybe_append_entry("space-rev", Map.get(commit_fields, :space_rev))

    sign_mac_headers(@commit_header, @commit_tag, dict, target, opts)
  end

  @doc """
  Verifies an `Atproto-Space-Commit` RFC 9421 MAC response header map using
  either the recipient's 32-byte P-256 private KEM key (`{:kem_priv, priv}`)
  or a pre-derived 32-byte MAC key (`{:mac_key, key}`).
  """
  @spec verify_commit_headers(map(), {:kem_priv, binary()} | {:mac_key, binary()}, keyword()) ::
          {:ok, map()} | {:error, term()}
  def verify_commit_headers(headers, key_material, opts \\ []) when is_map(headers) do
    verify_mac_headers(headers, @commit_header, @commit_tag, key_material, opts)
  end

  @doc """
  Signs an `Atproto-Space-Record` RFC 9421 MAC header set.

  `record_fields` keys: `:uri`, `:cid`, and optional `:rev`.
  """
  @spec sign_record_headers(map(), String.t() | binary() | map(), keyword()) ::
          {:ok, %{String.t() => String.t()}} | {:error, term()}
  def sign_record_headers(record_fields, target, opts \\ []) when is_map(record_fields) do
    dict =
      [
        {"uri", record_fields.uri},
        {"cid", record_fields.cid}
      ]
      |> maybe_append_entry("rev", Map.get(record_fields, :rev))

    sign_mac_headers(@record_header, @record_tag, dict, target, opts)
  end

  @doc """
  Verifies an `Atproto-Space-Record` RFC 9421 MAC response header map.
  """
  @spec verify_record_headers(map(), {:kem_priv, binary()} | {:mac_key, binary()}, keyword()) ::
          {:ok, map()} | {:error, term()}
  def verify_record_headers(headers, key_material, opts \\ []) when is_map(headers) do
    verify_mac_headers(headers, @record_header, @record_tag, key_material, opts)
  end

  # ---------------------------------------------------------------------------
  # Internal Helpers
  # ---------------------------------------------------------------------------

  defp sign_mac_headers(header_name, tag, dict_entries, target, opts) do
    with {:ok, label, key_info} <- resolve_mac_key_for_signing(target, opts) do
      header_value = HttpSig.serialize_dictionary(dict_entries)
      now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

      sig_params = [
        created: now,
        keyid: key_info.enc_did_key,
        alg: "hmac-sha256",
        tag: tag
      ]

      components = [{header_name, [{"sf", true}]}]
      message = %{headers: %{header_name => header_value}}

      with {:ok, signed} <-
             HttpSig.sign(
               label,
               components,
               sig_params,
               message,
               {:hmac_sha256, key_info.mac_key}
             ) do
        {:ok,
         %{
           header_name => header_value,
           "signature-input" => signed.signature_input,
           "signature" => signed.signature,
           "vary" => "Accept-Signature"
         }}
      end
    end
  end

  defp verify_mac_headers(headers, header_name, tag, key_material, opts) do
    norm_headers = Map.new(headers, fn {k, v} -> {String.downcase(to_string(k)), v} end)

    with header_val when is_binary(header_val) <- Map.get(norm_headers, header_name),
         sig_input when is_binary(sig_input) <- Map.get(norm_headers, "signature-input"),
         sig when is_binary(sig) <- Map.get(norm_headers, "signature"),
         {:ok, _verified} <-
           HttpSig.verify(
             sig_input,
             sig,
             %{headers: norm_headers},
             fn %{keyid: keyid} -> resolve_verify_mac_key(keyid, key_material) end,
             Keyword.merge(
               [
                 exact_components: [header_name],
                 expected_tag: tag,
                 expected_alg: "hmac-sha256"
               ],
               opts
             )
           ),
         {:ok, parsed_dict} <- HttpSig.parse_dictionary(header_val) do
      {:ok, Map.new(parsed_dict, fn {k, {v, _params}} -> {k, v} end)}
    else
      {:error, _} -> {:error, :invalid_space_mac}
      _ -> {:error, :invalid_space_mac}
    end
  end

  defp resolve_verify_mac_key(_keyid, {:mac_key, mac_key}) when byte_size(mac_key) == 32 do
    {:ok, {:hmac_sha256, mac_key}}
  end

  defp resolve_verify_mac_key(keyid, {:kem_priv, priv})
       when is_binary(keyid) and byte_size(priv) == 32 do
    case derive_receiver_key(keyid, priv) do
      {:ok, mac_key} -> {:ok, {:hmac_sha256, mac_key}}
      {:error, _} -> {:error, :invalid_space_mac}
    end
  end

  defp resolve_verify_mac_key(_, _), do: {:error, :invalid_space_mac}

  defp resolve_mac_key_for_signing(target, opts) do
    case {opts[:mac_key], opts[:enc_did_key]} do
      {mac_key, enc_did_key} when byte_size(mac_key) == 32 and is_binary(enc_did_key) ->
        label = extract_label(target, opts)
        {:ok, label, %{mac_key: mac_key, enc_did_key: enc_did_key}}

      _ ->
        with {:ok, label, recipient} <- extract_target(target, opts),
             {:ok, derived} <- derive_sender_key(recipient, opts) do
          {:ok, label, derived}
        end
    end
  end

  defp extract_label(%{label: label}, _opts) when is_binary(label), do: label
  defp extract_label(_, opts), do: Keyword.get(opts, :label, "mac")

  defp extract_target(%{label: label, keyid: keyid}, opts) when is_binary(label) do
    with {:ok, pub} <- resolve_keyid_recipient(keyid, opts) do
      {:ok, label, pub}
    end
  end

  defp extract_target("did:key:" <> _ = did_key, opts) do
    {:ok, Keyword.get(opts, :label, "mac"), did_key}
  end

  defp extract_target("did:" <> _ = did, opts) do
    with {:ok, pub} <- Tokens.resolve_kem_key(did, opts) do
      {:ok, Keyword.get(opts, :label, "mac"), pub}
    end
  end

  defp extract_target(bin, opts) when is_binary(bin) and byte_size(bin) in [33, 65] do
    {:ok, Keyword.get(opts, :label, "mac"), bin}
  end

  defp extract_target(accept_sig_header, opts) when is_binary(accept_sig_header) do
    with {:ok, parsed} <- parse_accept_signature(accept_sig_header),
         {:ok, pub} <- resolve_keyid_recipient(parsed.keyid, opts) do
      {:ok, parsed.label, pub}
    end
  end

  defp extract_target(_, _), do: {:error, :invalid_space_mac}

  defp resolve_keyid_recipient("did:key:" <> _ = did_key, _opts), do: {:ok, did_key}

  defp resolve_keyid_recipient("did:" <> _ = did, opts) do
    did_base = did |> String.split("#", parts: 2) |> hd()
    Tokens.resolve_kem_key(did_base, opts)
  end

  defp resolve_keyid_recipient(_, _opts), do: {:error, :invalid_space_mac}

  defp normalize_recipient_pub("did:key:" <> _ = did_key), do: P256.from_did_key(did_key)

  defp normalize_recipient_pub(<<prefix, _::binary-32>> = pub) when prefix in [2, 3],
    do: {:ok, pub}

  defp normalize_recipient_pub(<<4, _::binary-64>> = pub), do: {:ok, pub}
  defp normalize_recipient_pub(_), do: {:error, :invalid_space_mac}

  defp normalize_enc("did:key:" <> _ = did_key) do
    with {:ok, comp} <- P256.from_did_key(did_key),
         {:ok, unc} <- P256.decompress(comp) do
      {:ok, unc}
    else
      _ -> {:error, :invalid_space_mac}
    end
  end

  defp normalize_enc(<<prefix, _::binary-32>> = comp) when prefix in [2, 3] do
    case P256.decompress(comp) do
      {:ok, unc} -> {:ok, unc}
      _ -> {:error, :invalid_space_mac}
    end
  end

  defp normalize_enc(<<4, _::binary-64>> = unc), do: {:ok, unc}
  defp normalize_enc(_), do: {:error, :invalid_space_mac}

  defp maybe_append_entry(list, _k, nil), do: list
  defp maybe_append_entry(list, k, v), do: list ++ [{k, v}]
end
