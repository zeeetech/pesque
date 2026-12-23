defmodule Pesque.Crypto.HttpSig do
  @moduledoc """
  Pure Elixir RFC 8941 Structured Fields and RFC 9421 HTTP Message Signatures
  used by ATProto Spaces federated sync credentials (`ecdsa-p256-sha256` / `es256`)
  and HPKE-derived commit/record MACs (`hmac-sha256`).
  """

  alias Pesque.Crypto.P256

  @type bare_item ::
          String.t() | integer() | boolean() | {:token, String.t()} | {:bytes, binary()}
  @type sf_params :: [{String.t(), bare_item()}]
  @type sf_item :: {bare_item(), sf_params()}
  @type sf_member :: sf_item() | {:list, [sf_item()], sf_params()}
  @type sf_dict :: [{String.t(), sf_member()}]

  @type component_id :: String.t() | {String.t(), sf_params()}
  @type key_spec :: {:hmac_sha256, binary()} | {:es256, binary()}

  @default_clock_skew 5

  # ---------------------------------------------------------------------------
  # RFC 8941 Structured Fields Serialization
  # ---------------------------------------------------------------------------

  @doc "Serializes a single RFC 8941 item with optional parameters."
  @spec serialize_item(bare_item(), sf_params()) :: String.t()
  def serialize_item(value, params \\ []) do
    serialize_bare(value) <> serialize_params(params)
  end

  @doc "Serializes an RFC 8941 inner list with optional parameters."
  @spec serialize_inner_list([sf_item() | bare_item()], sf_params()) :: String.t()
  def serialize_inner_list(items, params \\ []) when is_list(items) do
    inner =
      items
      |> Enum.map(fn
        {val, item_params} when is_list(item_params) -> serialize_item(val, item_params)
        val -> serialize_item(val, [])
      end)
      |> Enum.join(" ")

    "(" <> inner <> ")" <> serialize_params(params)
  end

  @doc "Serializes an RFC 8941 dictionary preserving entry order."
  @spec serialize_dictionary(sf_dict()) :: String.t()
  def serialize_dictionary(entries) when is_list(entries) do
    entries
    |> Enum.map(fn
      {key, {:list, items, params}} ->
        key <> "=" <> serialize_inner_list(items, params)

      {key, {true, params}} when is_list(params) ->
        key <> serialize_params(params)

      {key, {val, params}} when is_list(params) ->
        key <> "=" <> serialize_item(val, params)

      {key, true} ->
        key

      {key, val} ->
        key <> "=" <> serialize_item(val, [])
    end)
    |> Enum.join(", ")
  end

  defp serialize_bare(val) when is_binary(val) do
    escaped =
      val
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    "\"" <> escaped <> "\""
  end

  defp serialize_bare(val) when is_integer(val), do: Integer.to_string(val)
  defp serialize_bare(true), do: "?1"
  defp serialize_bare(false), do: "?0"
  defp serialize_bare({:token, tok}) when is_binary(tok), do: tok
  defp serialize_bare({:bytes, bin}) when is_binary(bin), do: ":" <> Base.encode64(bin) <> ":"

  defp serialize_params([]), do: ""

  defp serialize_params(params) when is_list(params) do
    Enum.map_join(params, fn
      {k, true} -> ";" <> to_string(k)
      {k, v} -> ";" <> to_string(k) <> "=" <> serialize_bare(v)
    end)
  end

  # ---------------------------------------------------------------------------
  # RFC 8941 Structured Fields Parsing
  # ---------------------------------------------------------------------------

  @doc "Parses an RFC 8941 dictionary into an ordered list of `{key, member}` tuples."
  @spec parse_dictionary(String.t()) :: {:ok, sf_dict()} | {:error, :invalid_sf}
  def parse_dictionary(input) when is_binary(input) do
    case skip_sp(input) do
      "" -> {:ok, []}
      rest -> do_parse_dict(rest, [])
    end
  end

  def parse_dictionary(_), do: {:error, :invalid_sf}

  @doc "Parses an RFC 8941 item (value + parameters)."
  @spec parse_item(String.t()) :: {:ok, sf_item()} | {:error, :invalid_sf}
  def parse_item(input) when is_binary(input) do
    with {:ok, item, rest} <- take_item(skip_sp(input)),
         "" <- skip_sp(rest) do
      {:ok, item}
    else
      _ -> {:error, :invalid_sf}
    end
  end

  def parse_item(_), do: {:error, :invalid_sf}

  @doc "Canonicalizes an RFC 8941 dictionary (or item fallback) for RFC 9421 `;sf` normalization."
  @spec canonicalize_sf(String.t()) :: {:ok, String.t()} | {:error, :invalid_sf}
  def canonicalize_sf(input) when is_binary(input) do
    case parse_dictionary(input) do
      {:ok, dict} ->
        {:ok, serialize_dictionary(dict)}

      {:error, :invalid_sf} ->
        case parse_item(input) do
          {:ok, {val, params}} -> {:ok, serialize_item(val, params)}
          error -> error
        end
    end
  end

  def canonicalize_sf(_), do: {:error, :invalid_sf}

  defp do_parse_dict(rest, acc) do
    with {:ok, key, after_key} <- take_key(rest),
         {:ok, member, after_member} <- take_dict_member(after_key) do
      acc = put_dict_entry(acc, key, member)
      after_ows = skip_ows(after_member)

      case after_ows do
        "" ->
          {:ok, Enum.reverse(acc)}

        <<?,, tail::binary>> ->
          case skip_ows(tail) do
            "" -> {:error, :invalid_sf}
            next -> do_parse_dict(next, acc)
          end

        _ ->
          {:error, :invalid_sf}
      end
    end
  end

  defp put_dict_entry(acc, key, member) do
    case Enum.split_with(acc, fn {k, _} -> k == key end) do
      {[], _} -> [{key, member} | acc]
      {[_ | _], others} -> [{key, member} | others]
    end
  end

  defp take_dict_member(<<?=, rest::binary>>) do
    case rest do
      <<?(, _::binary>> -> take_inner_list(rest)
      _ -> take_item(rest)
    end
  end

  defp take_dict_member(rest) do
    with {:ok, params, after_params} <- take_params(rest) do
      {:ok, {true, params}, after_params}
    end
  end

  defp take_inner_list(<<?(, rest::binary>>) do
    with {:ok, items, after_list} <- do_parse_inner_list(skip_sp(rest), []),
         {:ok, params, after_params} <- take_params(after_list) do
      {:ok, {:list, items, params}, after_params}
    end
  end

  defp do_parse_inner_list(<<?), rest::binary>>, acc), do: {:ok, Enum.reverse(acc), rest}
  defp do_parse_inner_list("", _acc), do: {:error, :invalid_sf}

  defp do_parse_inner_list(rest, acc) do
    with {:ok, item, after_item} <- take_item(rest) do
      case after_item do
        <<?), tail::binary>> ->
          {:ok, Enum.reverse([item | acc]), tail}

        <<?\s, tail::binary>> ->
          do_parse_inner_list(skip_sp(tail), [item | acc])

        _ ->
          {:error, :invalid_sf}
      end
    end
  end

  defp take_item(rest) do
    with {:ok, bare, after_bare} <- take_bare_item(rest),
         {:ok, params, after_params} <- take_params(after_bare) do
      {:ok, {bare, params}, after_params}
    end
  end

  defp take_bare_item(<<?", rest::binary>>), do: take_string(rest, [])
  defp take_bare_item(<<?:, rest::binary>>), do: take_bytes(rest, [])
  defp take_bare_item(<<??, ?1, rest::binary>>), do: {:ok, true, rest}
  defp take_bare_item(<<??, ?0, rest::binary>>), do: {:ok, false, rest}

  defp take_bare_item(<<?-, c, _::binary>> = bin) when c in ?0..?9, do: take_integer(bin)
  defp take_bare_item(<<c, _::binary>> = bin) when c in ?0..?9, do: take_integer(bin)

  defp take_bare_item(<<c, _::binary>> = bin)
       when c in ?a..?z or c in ?A..?Z or c == ?* do
    take_token(bin, [])
  end

  defp take_bare_item(_), do: {:error, :invalid_sf}

  defp take_string(<<?", rest::binary>>, acc) do
    {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp take_string(<<?\\, c, rest::binary>>, acc) when c in [?", ?\\] do
    take_string(rest, [c | acc])
  end

  defp take_string(<<c, rest::binary>>, acc) when c >= 0x20 and c <= 0x7E and c != ?\\ do
    take_string(rest, [c | acc])
  end

  defp take_string(_, _acc), do: {:error, :invalid_sf}

  defp take_bytes(<<?:, rest::binary>>, acc) do
    b64 = acc |> Enum.reverse() |> IO.iodata_to_binary()

    case Base.decode64(b64) do
      {:ok, decoded} -> {:ok, {:bytes, decoded}, rest}
      :error -> {:error, :invalid_sf}
    end
  end

  defp take_bytes(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?+, ?/, ?=] do
    take_bytes(rest, [c | acc])
  end

  defp take_bytes(_, _acc), do: {:error, :invalid_sf}

  defp take_integer(bin) do
    case Regex.run(~r/\A(-?[0-9]{1,15})(.*)\z/s, bin) do
      [_, num_str, rest] -> {:ok, String.to_integer(num_str), rest}
      _ -> {:error, :invalid_sf}
    end
  end

  defp take_token(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or
              c in [?!, ?#, ?$, ?%, ?&, ?', ?*, ?+, ?-, ?., ?^, ?_, ?`, ?|, ?~, ?:, ?/] do
    take_token(rest, [c | acc])
  end

  defp take_token(rest, acc) when acc != [] do
    {:ok, {:token, acc |> Enum.reverse() |> IO.iodata_to_binary()}, rest}
  end

  defp take_token(_, _), do: {:error, :invalid_sf}

  defp take_params(rest), do: do_take_params(rest, [])

  defp do_take_params(<<?;, rest::binary>>, acc) do
    with {:ok, key, after_key} <- take_key(skip_sp(rest)) do
      case after_key do
        <<?=, tail::binary>> ->
          with {:ok, val, after_val} <- take_bare_item(tail) do
            do_take_params(after_val, put_dict_entry(acc, key, val))
          end

        _ ->
          do_take_params(after_key, put_dict_entry(acc, key, true))
      end
    end
  end

  defp do_take_params(rest, acc), do: {:ok, Enum.reverse(acc), rest}

  defp take_key(<<c, rest::binary>>) when c in ?a..?z or c == ?* do
    do_take_key(rest, [c])
  end

  defp take_key(_), do: {:error, :invalid_sf}

  defp do_take_key(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?0..?9 or c in [?_, ?-, ?., ?*] do
    do_take_key(rest, [c | acc])
  end

  defp do_take_key(rest, acc) do
    {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  end

  defp skip_sp(<<?\s, rest::binary>>), do: skip_sp(rest)
  defp skip_sp(rest), do: rest

  defp skip_ows(<<c, rest::binary>>) when c in [?\s, ?\t], do: skip_ows(rest)
  defp skip_ows(rest), do: rest

  # ---------------------------------------------------------------------------
  # RFC 9530 Content-Digest
  # ---------------------------------------------------------------------------

  @doc "Builds an RFC 9530 SHA-256 `Content-Digest` header value."
  @spec content_digest(binary()) :: String.t()
  def content_digest(body) when is_binary(body) do
    "sha-256=:" <> Base.encode64(:crypto.hash(:sha256, body)) <> ":"
  end

  @doc "Verifies an RFC 9530 `Content-Digest` header containing a `sha-256` member."
  @spec verify_content_digest(String.t(), binary()) :: :ok | {:error, :invalid_content_digest}
  def verify_content_digest(header, body) when is_binary(header) and is_binary(body) do
    with {:ok, dict} <- parse_dictionary(header),
         {_, {{:bytes, digest}, _params}} <- List.keyfind(dict, "sha-256", 0),
         true <- byte_size(digest) == 32,
         true <- :crypto.hash_equals(digest, :crypto.hash(:sha256, body)) do
      :ok
    else
      _ -> {:error, :invalid_content_digest}
    end
  end

  def verify_content_digest(_, _), do: {:error, :invalid_content_digest}

  # ---------------------------------------------------------------------------
  # RFC 9421 Signature Base, Signing & Verification
  # ---------------------------------------------------------------------------

  @doc "Formats the RFC 9421 `@signature-params` value for `components` and `params`."
  @spec signature_params([component_id()], sf_params() | keyword()) :: String.t()
  def signature_params(components, params) when is_list(components) and is_list(params) do
    norm_components = Enum.map(components, &normalize_component/1)
    norm_params = normalize_sig_params(params)
    serialize_inner_list(norm_components, norm_params)
  end

  @doc """
  Constructs the exact RFC 9421 Section 2.5 signature base string.

  `message` may include:
  - `:method` (e.g. `"GET"`, `"POST"`)
  - `:target_uri` (full URI string)
  - `:scheme` (e.g. `"https"`)
  - `:authority` (e.g. `"example.com"`)
  - `:path` (e.g. `"/xrpc/com.atproto.space.getLatestCommit"`)
  - `:query` (e.g. `"?space=..."` or `"space=..."` or `""`)
  - `:headers` (`%{lowercase_name => String.t() | [String.t()]}`)
  """
  @spec build_signature_base([component_id()], sf_params() | keyword(), map()) ::
          {:ok, String.t()} | {:error, term()}
  def build_signature_base(components, params, message)
      when is_list(components) and is_list(params) and is_map(message) do
    norm_components = Enum.map(components, &normalize_component/1)
    norm_params = normalize_sig_params(params)

    with {:ok, lines} <- build_component_lines(norm_components, message, []) do
      sig_params_line =
        "\"@signature-params\": " <> serialize_inner_list(norm_components, norm_params)

      {:ok, Enum.join(lines ++ [sig_params_line], "\n")}
    end
  end

  @doc """
  Signs an HTTP message according to RFC 9421 and returns the `Signature-Input`,
  `Signature`, and `signature_base`.
  """
  @spec sign(String.t(), [component_id()], sf_params() | keyword(), map(), key_spec()) ::
          {:ok, %{signature_input: String.t(), signature: String.t(), signature_base: String.t()}}
          | {:error, term()}
  def sign(label, components, params, message, key_spec)
      when is_binary(label) and is_list(components) and is_list(params) and is_map(message) do
    norm_params = ensure_alg_param(normalize_sig_params(params), key_spec)

    with {:ok, base} <- build_signature_base(components, norm_params, message),
         {:ok, raw_sig} <- compute_signature(base, key_spec) do
      sig_params = signature_params(components, norm_params)

      {:ok,
       %{
         signature_input: label <> "=" <> sig_params,
         signature: label <> "=:" <> Base.encode64(raw_sig) <> ":",
         signature_base: base
       }}
    end
  end

  @doc """
  Parses `Signature-Input` and `Signature` headers for a target `label` (or the
  first label if `label` is `nil`).
  """
  @spec parse_signature_headers(String.t(), String.t(), String.t() | nil) ::
          {:ok,
           %{
             label: String.t(),
             components: [{String.t(), sf_params()}],
             raw_params: sf_params(),
             params: map(),
             signature: binary()
           }}
          | {:error, term()}
  def parse_signature_headers(sig_input_header, sig_header, label \\ nil)
      when is_binary(sig_input_header) and is_binary(sig_header) do
    with {:ok, input_dict} <- parse_dictionary(sig_input_header),
         {:ok, sig_dict} <- parse_dictionary(sig_header),
         {:ok, chosen_label, {:list, raw_components, raw_params}} <-
           pick_input_entry(input_dict, label),
         {:ok, components} <- validate_components(raw_components),
         {_, {{:bytes, sig_bytes}, _}} <- List.keyfind(sig_dict, chosen_label, 0) do
      {:ok,
       %{
         label: chosen_label,
         components: components,
         raw_params: raw_params,
         params: Map.new(raw_params),
         signature: sig_bytes
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_signature_header}
    end
  end

  @doc """
  Verifies an RFC 9421 signed HTTP message.

  `key_resolver` receives `%{label, alg, keyid, params, components}` and must
  return `{:ok, {:hmac_sha256, secret}}` or `{:ok, {:es256, pub_bytes}}` or
  `{:error, reason}`.

  Supported `opts`:
  - `:label` — require a specific signature label
  - `:exact_components` — require the exact ordered list of covered component names
  - `:required_components` — require at least these component names to be covered
  - `:expected_tag` — require `tag` parameter equality
  - `:expected_alg` — require `alg` (string or list of strings)
  - `:max_age` — maximum age in seconds for `created` parameter
  - `:clock_skew` — future clock skew allowance in seconds (default `5`)
  - `:now` — unix timestamp override for deterministic testing
  """
  @spec verify(
          String.t(),
          String.t(),
          map(),
          (map() -> {:ok, key_spec()} | {:error, term()}),
          keyword()
        ) ::
          {:ok, %{label: String.t(), components: [{String.t(), sf_params()}], params: map()}}
          | {:error, term()}
  def verify(sig_input_header, sig_header, message, key_resolver, opts \\ [])
      when is_binary(sig_input_header) and is_binary(sig_header) and is_map(message) and
             is_function(key_resolver, 1) do
    with {:ok, parsed} <- parse_signature_headers(sig_input_header, sig_header, opts[:label]),
         :ok <- check_components(parsed.components, opts),
         :ok <- check_tag(parsed.params, opts[:expected_tag]),
         :ok <- check_alg(parsed.params, opts[:expected_alg]),
         :ok <- check_timestamps(parsed.params, opts),
         {:ok, base} <- build_signature_base(parsed.components, parsed.raw_params, message),
         {:ok, key_spec} <-
           key_resolver.(%{
             label: parsed.label,
             alg: Map.get(parsed.params, "alg"),
             keyid: Map.get(parsed.params, "keyid"),
             params: parsed.params,
             components: parsed.components
           }),
         :ok <- verify_signature(base, parsed.signature, key_spec, Map.get(parsed.params, "alg")) do
      {:ok, %{label: parsed.label, components: parsed.components, params: parsed.params}}
    end
  end

  @doc "Parses an RFC 9421 `Accept-Signature` header."
  @spec parse_accept_signature(String.t()) ::
          {:ok, [%{label: String.t(), components: [{String.t(), sf_params()}], params: map()}]}
          | {:error, :invalid_sf}
  def parse_accept_signature(header) when is_binary(header) do
    with {:ok, dict} <- parse_dictionary(header) do
      Enum.reduce_while(dict, {:ok, []}, fn
        {label, {:list, raw_components, raw_params}}, {:ok, acc} ->
          case validate_components(raw_components) do
            {:ok, components} ->
              entry = %{label: label, components: components, params: Map.new(raw_params)}
              {:cont, {:ok, [entry | acc]}}

            {:error, _} ->
              {:halt, {:error, :invalid_sf}}
          end

        _, _ ->
          {:halt, {:error, :invalid_sf}}
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        err -> err
      end
    end
  end

  def parse_accept_signature(_), do: {:error, :invalid_sf}

  @doc "Formats an RFC 9421 `Accept-Signature` header entry."
  @spec format_accept_signature(String.t(), [component_id()], sf_params() | keyword()) ::
          String.t()
  def format_accept_signature(label, components, params \\ [])
      when is_binary(label) and is_list(components) and is_list(params) do
    label <> "=" <> signature_params(components, params)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp normalize_component({name, params}) when is_binary(name) and is_list(params) do
    {String.downcase(name), Enum.map(params, fn {k, v} -> {to_string(k), v} end)}
  end

  defp normalize_component(name) when is_binary(name), do: {String.downcase(name), []}

  defp normalize_sig_params(params) do
    params
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Enum.map(fn {k, v} -> {to_string(k), v} end)
  end

  defp ensure_alg_param(params, {:hmac_sha256, _}) do
    if List.keymember?(params, "alg", 0), do: params, else: params ++ [{"alg", "hmac-sha256"}]
  end

  defp ensure_alg_param(params, {:es256, _}) do
    if List.keymember?(params, "alg", 0),
      do: params,
      else: params ++ [{"alg", "ecdsa-p256-sha256"}]
  end

  defp build_component_lines([], _message, acc), do: {:ok, Enum.reverse(acc)}

  defp build_component_lines([{name, params} | rest], message, acc) do
    with {:ok, value} <- resolve_component(name, params, message) do
      line = serialize_item(name, params) <> ": " <> value
      build_component_lines(rest, message, [line | acc])
    end
  end

  defp resolve_component("@method", _params, message) do
    case Map.get(message, :method) do
      m when is_binary(m) and m != "" -> {:ok, String.upcase(m)}
      _ -> {:error, {:missing_component, "@method"}}
    end
  end

  defp resolve_component("@target-uri", _params, message) do
    case Map.get(message, :target_uri) do
      uri when is_binary(uri) and uri != "" -> {:ok, uri}
      _ -> build_target_uri(message)
    end
  end

  defp resolve_component("@scheme", _params, message) do
    case Map.get(message, :scheme) do
      s when is_binary(s) and s != "" -> {:ok, String.downcase(s)}
      _ -> {:error, {:missing_component, "@scheme"}}
    end
  end

  defp resolve_component("@authority", _params, message) do
    case Map.get(message, :authority) do
      a when is_binary(a) and a != "" -> {:ok, String.downcase(a)}
      _ -> {:error, {:missing_component, "@authority"}}
    end
  end

  defp resolve_component("@path", _params, message) do
    case Map.get(message, :path) do
      "" -> {:ok, "/"}
      p when is_binary(p) -> {:ok, p}
      _ -> {:error, {:missing_component, "@path"}}
    end
  end

  defp resolve_component("@query", _params, message) do
    case Map.get(message, :query) do
      nil -> {:ok, "?"}
      "" -> {:ok, "?"}
      <<"?", _::binary>> = q -> {:ok, q}
      q when is_binary(q) -> {:ok, "?" <> q}
      _ -> {:error, {:missing_component, "@query"}}
    end
  end

  defp resolve_component("@request-target", _params, message) do
    with {:ok, path} <- resolve_component("@path", [], message) do
      case Map.get(message, :query) do
        nil -> {:ok, path}
        "" -> {:ok, path}
        <<"?", _::binary>> = q -> {:ok, path <> q}
        q when is_binary(q) -> {:ok, path <> "?" <> q}
      end
    end
  end

  defp resolve_component(<<"@", _::binary>> = unknown, _params, _message) do
    {:error, {:unsupported_component, unknown}}
  end

  defp resolve_component(header_name, params, message) do
    headers = Map.get(message, :headers, %{})
    raw = fetch_header(headers, header_name)

    case raw do
      nil ->
        {:error, {:missing_component, header_name}}

      value ->
        if List.keyfind(params, "sf", 0) == {"sf", true} do
          canonicalize_sf(value)
        else
          {:ok, normalize_header_value(value)}
        end
    end
  end

  defp build_target_uri(message) do
    with {:ok, scheme} <- resolve_component("@scheme", [], message),
         {:ok, authority} <- resolve_component("@authority", [], message),
         {:ok, path} <- resolve_component("@path", [], message) do
      query =
        case Map.get(message, :query) do
          nil -> ""
          "" -> ""
          <<"?", _::binary>> = q -> q
          q when is_binary(q) -> "?" <> q
        end

      {:ok, scheme <> "://" <> authority <> path <> query}
    else
      _ -> {:error, {:missing_component, "@target-uri"}}
    end
  end

  defp fetch_header(headers, name) when is_map(headers) do
    target = String.downcase(name)

    case Map.fetch(headers, target) do
      {:ok, val} ->
        join_header_values(val)

      :error ->
        Enum.find_value(headers, fn {k, v} ->
          if String.downcase(to_string(k)) == target, do: join_header_values(v)
        end)
    end
  end

  defp fetch_header(headers, name) when is_list(headers) do
    target = String.downcase(name)

    values =
      for {k, v} <- headers, String.downcase(to_string(k)) == target do
        String.trim(to_string(v))
      end

    case values do
      [] -> nil
      list -> Enum.join(list, ", ")
    end
  end

  defp join_header_values(v) when is_binary(v), do: v
  defp join_header_values(vs) when is_list(vs), do: Enum.map_join(vs, ", ", &String.trim/1)
  defp join_header_values(_), do: nil

  defp normalize_header_value(val) do
    val
    |> String.trim()
    |> String.replace(~r/[ \t]*\r?\n[ \t]+/, " ")
  end

  defp compute_signature(base, {:hmac_sha256, secret}) when is_binary(secret) do
    {:ok, :crypto.mac(:hmac, :sha256, secret, base)}
  end

  defp compute_signature(base, {:es256, priv}) when is_binary(priv) and byte_size(priv) == 32 do
    {:ok, P256.sign(priv, base)}
  end

  defp compute_signature(_, _), do: {:error, :unsupported_algorithm}

  defp verify_signature(base, sig, {:hmac_sha256, secret}, alg)
       when is_binary(secret) and byte_size(sig) == 32 and (is_nil(alg) or alg == "hmac-sha256") do
    expected = :crypto.mac(:hmac, :sha256, secret, base)
    if :crypto.hash_equals(expected, sig), do: :ok, else: {:error, :invalid_signature}
  end

  defp verify_signature(base, sig, {:es256, pub}, alg)
       when is_binary(pub) and byte_size(sig) == 64 and
              (is_nil(alg) or alg in ["ecdsa-p256-sha256", "es256"]) do
    if P256.verify(pub, base, sig), do: :ok, else: {:error, :invalid_signature}
  end

  defp verify_signature(_, _, _, _), do: {:error, :invalid_signature}

  defp pick_input_entry([], _label), do: {:error, :invalid_signature_header}

  defp pick_input_entry([{first_label, {:list, _, _} = member} | _], nil) do
    {:ok, first_label, member}
  end

  defp pick_input_entry(dict, label) when is_binary(label) do
    case List.keyfind(dict, label, 0) do
      {^label, {:list, _, _} = member} -> {:ok, label, member}
      _ -> {:error, :signature_label_missing}
    end
  end

  defp pick_input_entry(_, _), do: {:error, :invalid_signature_header}

  defp validate_components(raw_components) do
    Enum.reduce_while(raw_components, {:ok, []}, fn
      {name, params}, {:ok, acc} when is_binary(name) ->
        {:cont, {:ok, [{String.downcase(name), params} | acc]}}

      _, _ ->
        {:halt, {:error, :invalid_signature_header}}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp check_components(components, opts) do
    names = Enum.map(components, &elem(&1, 0))

    cond do
      length(Enum.uniq(names)) != length(names) ->
        {:error, :duplicate_component}

      is_list(opts[:exact_components]) ->
        expected = Enum.map(opts[:exact_components], &String.downcase/1)
        if names == expected, do: :ok, else: {:error, :invalid_covered_components}

      is_list(opts[:required_components]) ->
        missing =
          opts[:required_components]
          |> Enum.map(&String.downcase/1)
          |> Enum.reject(&(&1 in names))

        if missing == [], do: :ok, else: {:error, :missing_required_components}

      true ->
        :ok
    end
  end

  defp check_tag(_params, nil), do: :ok

  defp check_tag(params, expected) when is_binary(expected) do
    if Map.get(params, "tag") == expected, do: :ok, else: {:error, :invalid_signature_tag}
  end

  defp check_alg(_params, nil), do: :ok

  defp check_alg(params, expected) when is_binary(expected) do
    if Map.get(params, "alg") == expected, do: :ok, else: {:error, :unsupported_algorithm}
  end

  defp check_alg(params, allowed) when is_list(allowed) do
    if Map.get(params, "alg") in allowed, do: :ok, else: {:error, :unsupported_algorithm}
  end

  defp check_timestamps(params, opts) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)
    skew = Keyword.get(opts, :clock_skew, @default_clock_skew)
    max_age = opts[:max_age]

    with :ok <- check_created(Map.get(params, "created"), now, skew, max_age),
         :ok <- check_expires(Map.get(params, "expires"), now, skew) do
      :ok
    end
  end

  defp check_created(nil, _now, _skew, nil), do: :ok
  defp check_created(nil, _now, _skew, _max_age), do: {:error, :missing_created}

  defp check_created(created, now, skew, max_age) when is_integer(created) do
    cond do
      created > now + skew -> {:error, :signature_from_future}
      is_integer(max_age) and now - created > max_age + skew -> {:error, :signature_expired}
      true -> :ok
    end
  end

  defp check_created(_, _, _, _), do: {:error, :invalid_signature_header}

  defp check_expires(nil, _now, _skew), do: :ok

  defp check_expires(expires, now, skew) when is_integer(expires) do
    if expires + skew < now, do: {:error, :signature_expired}, else: :ok
  end

  defp check_expires(_, _, _), do: {:error, :invalid_signature_header}
end
