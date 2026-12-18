defmodule PesqueWeb.Csp do
  @moduledoc """
  The content-security policies the server answers with.

  `strict/0` is the API surface: nothing loads, nothing frames. A page that
  links this origin's stylesheet, fonts and icon widens it to `pages/0`, and a
  page that posts a form widens it once more with `form-action 'self'`. None of
  them allows a script: the browser pages ship no JavaScript, so a script would
  have nothing legitimate to run.

  `form/1` widens the form policy with the origin the form's answer redirects
  to. A browser checks `form-action` against every hop a submission takes, so
  the consent form, which posts here and is answered with a redirect to the
  client, has to name the client's origin as well.
  """

  @strict "default-src 'none'; base-uri 'none'; frame-ancestors 'none'"
  @pages @strict <> "; style-src 'self'; img-src 'self'; font-src 'self'"
  @form @pages <> "; form-action 'self'"
  @dangerous_schemes ~w(javascript data vbscript file blob about ws wss ftp mailto tel)
  @scheme_format ~r/\A[a-z][a-z0-9+.-]*\z/
  @unsafe_source_chars ~r/[\x00-\x1F\x7F\s,;'"#]/u

  @doc "The policy for the JSON and protocol surface."
  def strict, do: @strict

  @doc "The policy for a page: the landing, a handle page, an error page."
  def pages, do: @pages

  @doc "The policy for a page that posts a form: the consent page, signup."
  def form, do: @form

  @doc """
  The form policy for a page whose submission is answered with a redirect to
  `redirect_uri`: `form/0` plus that URI's origin, or, for a native app's
  private-use scheme, its scheme.

  The URI was checked against the client's metadata before the page was built,
  so this only reads it. A URI that names neither an origin nor a scheme leaves
  the policy at `form/0`.
  """
  def form(redirect_uri) when is_binary(redirect_uri) do
    case source(redirect_uri) do
      nil -> @form
      source -> @pages <> "; form-action 'self' " <> source
    end
  end

  defp source(redirect_uri) when is_binary(redirect_uri) do
    with false <- Regex.match?(@unsafe_source_chars, redirect_uri),
         {:ok, uri} <- URI.new(redirect_uri),
         true <- is_nil(uri.userinfo),
         true <- is_nil(uri.fragment),
         scheme when is_binary(scheme) <- normalized_scheme(uri.scheme),
         true <- Regex.match?(@scheme_format, scheme),
         false <- scheme in @dangerous_schemes do
      source_for(scheme, uri)
    else
      _other -> nil
    end
  end

  defp source_for(scheme, %URI{host: host, port: port}) when is_binary(host) and host != "" do
    case csp_host(host) do
      nil ->
        nil

      formatted_host ->
        port = if is_nil(port), do: "", else: ":#{port}"
        "#{scheme}://#{formatted_host}#{port}"
    end
  end

  defp source_for(scheme, %URI{}) when scheme not in ["http", "https"], do: "#{scheme}:"
  defp source_for(_scheme, _uri), do: nil

  defp csp_host(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, _address} ->
        if String.contains?(host, ":"), do: "[#{host}]", else: host

      {:error, _reason} ->
        if valid_hostname?(host), do: host
    end
  end

  defp valid_hostname?(host) do
    byte_size(host) <= 253 and
      host
      |> String.split(".")
      |> Enum.all?(fn label ->
        byte_size(label) in 1..63 and
          Regex.match?(~r/\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z/i, label)
      end)
  end

  defp normalized_scheme(scheme) when is_binary(scheme), do: String.downcase(scheme)
  defp normalized_scheme(_scheme), do: nil
end
