defmodule PesqueWeb.OAuth.AuthorizationController do
  @moduledoc """
  PAR and the authorize page.

  PAR is where the whole authorization request is validated, against the
  client's own published metadata, and turned into a `request_uri`. Nothing
  after it re-validates: the authorize endpoint reads a row.

  The authorize page is the account authentication the atproto profile requires
  inside the authorization flow. It reuses `Pesque.Accounts.verify_login/2`, so
  there is one credential store and one password hash per account, and the same
  argon2 work a session login does. A successful login here is not a session:
  it authorizes one request and grants nothing that outlives the code.

  The page is built here rather than through a view layer, like the rest of the
  browser surface: the shell is `PesqueWeb.Layout`, the body is the consent
  form, and the language is whatever `PesqueWeb.Plugs.SetLocale` resolved for
  the request, the same locale the permission sets are shown in. It is served
  with a CSP that permits the stylesheet, a form posting to this origin and the
  redirect to the client's origin it is answered with, and nothing else: no
  script, no framing.

  The scope list is shown because the spec requires the approval prompt to
  identify the client and describe what was asked for, and the full client_id
  URL is shown because an untrusted client's `client_name` is a claim anybody
  can make.
  """

  use Phoenix.Controller, formats: [:html, :json]
  use Gettext, backend: PesqueWeb.Gettext

  import PesqueWeb.HTML, only: [escape: 1]

  alias Pesque.Accounts
  alias Pesque.OAuth
  alias Pesque.OAuth.ClientAuth
  alias Pesque.OAuth.Permission
  alias Pesque.OAuth.PermissionSets
  alias PesqueWeb.Csp
  alias PesqueWeb.ErrorHTML
  alias PesqueWeb.HTML
  alias PesqueWeb.Layout
  alias PesqueWeb.OAuth.Errors
  alias PesqueWeb.OAuth.Proof

  @scopes_field "scopes[]"

  @doc "RFC 9126: the client pushes the request and gets a reference back."
  def par(conn, params) do
    with {:ok, checked} <- Proof.check(conn),
         {:ok, client_auth} <- ClientAuth.authenticate(params),
         {:ok, %{request_uri: request_uri, expires_in: expires_in}} <-
           OAuth.push_request(
             params,
             checked.assigns.dpop_jkt,
             client_auth.client_auth_jkt,
             client_auth.metadata
           ) do
      checked
      |> Errors.no_store()
      |> Proof.with_nonce()
      |> put_status(:created)
      |> json(%{"request_uri" => request_uri, "expires_in" => expires_in})
    else
      {:error, reason, failed} -> Errors.render(failed, reason)
      {:error, reason} -> Errors.render(conn, client_auth_error(reason))
    end
  end

  @doc """
  The authorization interface.

  GET shows the login form for a pushed request. POST takes the credentials and
  a decision: approve mints a code and redirects, deny redirects back with
  `access_denied`.

  Only `client_id` and `request_uri` are read here. A request carrying
  `response_type`, `redirect_uri`, `scope` or `code_challenge` in the query has
  not been pushed, and is refused rather than honoured, which is what the
  `require_pushed_authorization_requests` flag in the metadata promises.
  """
  def authorize(conn, params) do
    with {:ok, request, request_uri} <-
           OAuth.fetch_request(params["request_uri"], params["client_id"]) do
      render_page(conn, request, request_uri)
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  def decide(conn, params) do
    case OAuth.fetch_request(params["request_uri"], params["client_id"]) do
      {:ok, request, request_uri} ->
        case decide(params, request_uri, request) do
          {:ok, result} ->
            redirect_to_client(conn, result)

          {:error, :invalid_credentials} ->
            if HTML.accepts_html?(conn) do
              render_page(conn, request, request_uri,
                status: 401,
                error:
                  gettext(
                    "Invalid handle, email, or password. Check your credentials and try again."
                  ),
                identifier: params["identifier"] || "",
                selected_scopes: MapSet.new(checked_scopes(params))
              )
            else
              Errors.render(conn, :invalid_credentials)
            end

          {:error, reason} ->
            render_error(conn, reason)
        end

      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  defp decide(%{"decision" => "approve"} = params, request_uri, request) do
    with {:ok, user} <- login(params) do
      OAuth.approve(request_uri, request.client_id, user, checked_scopes(params))
    end
  end

  defp decide(%{"decision" => "deny"}, request_uri, request) do
    OAuth.deny(request_uri, request.client_id)
  end

  defp decide(_params, _request_uri, _request), do: {:error, :invalid_credentials}

  # The checkbox values the consent page posted. The field carries the array
  # suffix, so a submission arrives as a list, one entry per ticked box; none
  # at all means the account holder unticked everything.
  defp checked_scopes(%{"scopes" => scopes}), do: List.wrap(scopes)
  defp checked_scopes(_params), do: []

  @doc """
  The consent checkboxes' field name.

  Plug reads a repeated plain field name as its last value, so the name carries
  the array suffix that makes the decoder build the list the grant is computed
  from. It is a function because the tests post the form through this very
  name: a page and a parser that share one string cannot drift apart the way
  they did when each spelled the name out itself.
  """
  def scopes_field, do: @scopes_field

  defp login(%{"identifier" => identifier, "password" => password}) do
    case Accounts.verify_login(identifier, password) do
      {:ok, user} -> {:ok, user}
      :error -> {:error, :invalid_credentials}
    end
  end

  # The approval redirect carries iss alongside code and state, because the
  # metadata says this server supports it and a client uses it to confirm that
  # the server which answered is the one it started with.
  defp redirect_to_client(conn, %{code: code} = result) do
    location =
      append_params(
        result.redirect_uri,
        %{
          "code" => code,
          "state" => result.state,
          "iss" => result.issuer
        },
        result.response_mode
      )

    conn |> Errors.no_store() |> redirect(external: location)
  end

  defp redirect_to_client(conn, %{error: error} = result) do
    location =
      append_params(
        result.redirect_uri,
        %{"error" => error, "state" => result.state},
        result.response_mode
      )

    conn |> Errors.no_store() |> redirect(external: location)
  end

  defp append_params(uri, params, "fragment") do
    parsed = URI.parse(uri)
    URI.to_string(%{parsed | fragment: URI.encode_query(params)})
  end

  defp append_params(uri, params, _query) do
    uri |> URI.parse() |> URI.append_query(URI.encode_query(params)) |> URI.to_string()
  end

  defp client_auth_error(:invalid_client), do: :invalid_client_assertion
  defp client_auth_error(reason), do: reason

  defp render_error(conn, reason) do
    if HTML.accepts_html?(conn) do
      {status, _code, _description} = Errors.to_oauth(reason)

      conn
      |> ErrorHTML.render_status(status,
        detail: html_error_detail(reason),
        cache_control: "no-store"
      )
      |> halt()
    else
      Errors.render(conn, reason)
    end
  end

  defp html_error_detail(:invalid_request_uri),
    do: gettext("This sign-in link is not valid. Go back to the app and start signing in again.")

  defp html_error_detail(:request_expired),
    do:
      gettext("This sign-in request has expired. Go back to the app and start signing in again.")

  defp html_error_detail(:request_already_used),
    do:
      gettext(
        "This sign-in request was already used. Go back to the app and start signing in again."
      )

  defp html_error_detail(_reason),
    do: gettext("This sign-in request could not be completed. Go back to the app and try again.")

  # The response must never be cached: a cached login page would carry a
  # request_uri nobody may replay.
  defp render_page(conn, request, request_uri, opts \\ []) do
    status = Keyword.get(opts, :status, 200)

    html =
      Layout.render(
        gettext("sign in to authorize"),
        page(request, request_uri, conn.assigns.lang, opts),
        locale: conn.assigns.locale,
        locale_hrefs: conn.assigns.locale_hrefs,
        home: "/",
        year: Date.utc_today().year
      )

    conn
    |> put_resp_content_type("text/html")
    |> Errors.no_store()
    |> put_resp_header("content-security-policy", Csp.form(request.redirect_uri))
    |> put_status(status)
    |> html(html)
  end

  # The scope list is the consent itself: atproto is always granted and is
  # shown as the fixed line the profile describes it by, and every other
  # requested scope is one pre-ticked checkbox the account holder can untick,
  # named by the sentence the permission grammar writes for it. An include:
  # names a permission set, so its label is the set's own title and detail and
  # its expansion is one click away; the checkbox narrows all of it or none.
  defp page(request, request_uri, lang, opts) do
    error = Keyword.get(opts, :error)
    identifier = Keyword.get(opts, :identifier, request.login_hint)
    selected_scopes = Keyword.get(opts, :selected_scopes, :all)

    """
    <div class="narrow">
      <section class="hero">
        <p class="eyebrow">// oauth</p>
        <h1>#{gettext("authorize")}</h1>
        <p class="pitch">#{gettext("This application is asking to act as you with these scopes:")}</p>
        <div class="win-frame client-card">
          <div class="win-bar">
            <span class="win-title">#{escape(gettext("client"))}</span>
            <span class="win-ctrl" aria-hidden="true"><span></span><span></span><span></span></span>
          </div>
          <div class="win-body">
            <p class="client">#{escape(request.client_id)}</p>
          </div>
        </div>
      </section>
      #{error_notice(error)}
      <form class="consent" method="post" action="/oauth/authorize">
        <ul class="scopes">#{scope_items(request.scope, lang, selected_scopes)}</ul>
        <input type="hidden" name="client_id" value="#{escape(request.client_id)}">
        <input type="hidden" name="request_uri" value="#{escape(request_uri)}">
        <div class="field">
          <label for="identifier">#{gettext("Handle or email")}</label>
          <input id="identifier" name="identifier" type="text" autocomplete="username" value="#{escape(identifier)}" required>
        </div>
        <div class="field">
          <label for="password">#{gettext("Password")}</label>
          <input id="password" name="password" type="password" autocomplete="current-password" required>
        </div>
        <div class="actions">
          <button class="btn primary" type="submit" name="decision" value="approve">#{gettext("Authorize")}</button>
          <button class="btn" type="submit" name="decision" value="deny" formnovalidate>#{gettext("Cancel")}</button>
        </div>
      </form>
    </div>
    """
  end

  defp error_notice(nil), do: ""
  defp error_notice(text), do: ~s(<p class="notice error" role="alert">#{escape(text)}</p>)

  @group_threshold 4
  @rpc_group_threshold_when_large 2
  @large_scope_count 8

  defp scope_items(scope, lang, selected_scopes) do
    entries =
      scope
      |> String.split(" ", trim: true)
      |> Enum.uniq()
      |> Enum.map(&{&1, Permission.parse_scope(&1)})

    groups = collapsible_groups(entries)

    entries
    |> Enum.reduce({[], MapSet.new()}, fn entry, {acc, emitted} ->
      case group_key(entry) do
        nil ->
          {[render_entry(entry, lang, selected_scopes) | acc], emitted}

        key ->
          case Map.fetch(groups, key) do
            {:ok, group_entries} ->
              if MapSet.member?(emitted, key) do
                {acc, emitted}
              else
                {[render_group(key, group_entries, selected_scopes) | acc],
                 MapSet.put(emitted, key)}
              end

            :error ->
              {[render_entry(entry, lang, selected_scopes) | acc], emitted}
          end
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  defp collapsible_groups(entries) do
    total = length(entries)

    rpc_min =
      if total >= @large_scope_count, do: @rpc_group_threshold_when_large, else: @group_threshold

    entries
    |> Enum.group_by(&group_key/1)
    |> Map.delete(nil)
    |> Enum.filter(fn
      {:repo, items} -> length(items) >= @group_threshold
      {:space, items} -> length(items) >= @group_threshold
      {{:rpc, _aud}, items} -> length(items) >= rpc_min
    end)
    |> Map.new()
  end

  defp group_key({_raw, {:ok, %Permission{resource: :repo}}}), do: :repo
  defp group_key({_raw, {:ok, %Permission{resource: :space}}}), do: :space
  defp group_key({_raw, {:ok, %Permission{resource: :rpc, aud: aud}}}), do: {:rpc, aud}
  defp group_key(_entry), do: nil

  defp render_group(key, group_entries, selected_scopes) do
    count = length(group_entries)
    summary = group_summary(key, count)

    items =
      Enum.map_join(group_entries, "\n", fn {_raw, {:ok, permission}} ->
        checkbox(permission, escape(Permission.describe(permission)), selected_scopes)
      end)

    "<li class=\"scope-group\"><details><summary>#{escape(summary)}</summary><ul>#{items}</ul></details></li>"
  end

  defp group_summary(:repo, count) do
    ngettext(
      "Repository records (%{count} permission)",
      "Repository records (%{count} permissions)",
      count,
      count: count
    )
  end

  defp group_summary(:space, count) do
    ngettext(
      "Spaces (%{count} permission)",
      "Spaces (%{count} permissions)",
      count,
      count: count
    )
  end

  defp group_summary({:rpc, "*"}, count) do
    ngettext(
      "Service calls on any service (%{count} permission)",
      "Service calls on any service (%{count} permissions)",
      count,
      count: count
    )
  end

  defp group_summary({:rpc, aud}, count) do
    ngettext(
      "Service calls on %{aud} (%{count} permission)",
      "Service calls on %{aud} (%{count} permissions)",
      count,
      aud: aud,
      count: count
    )
  end

  defp render_entry(
         {_raw, {:ok, %Permission{resource: :atproto} = permission}},
         _lang,
         _selected_scopes
       ) do
    "<li>#{escape(Permission.describe(permission))}</li>"
  end

  defp render_entry(
         {_raw, {:ok, %Permission{resource: :include} = permission}},
         lang,
         selected_scopes
       ) do
    include_item(permission, lang, selected_scopes)
  end

  defp render_entry({_raw, {:ok, permission}}, _lang, selected_scopes) do
    checkbox(permission, escape(Permission.describe(permission)), selected_scopes)
  end

  # A request on this page was validated at PAR, so this reads only as
  # what it is: a scope string this build could not describe.
  defp render_entry({raw, {:error, _reason}}, _lang, _selected_scopes) do
    "<li>#{escape(raw)}</li>"
  end

  defp include_item(permission, lang, selected_scopes) do
    case PermissionSets.resolve(permission.nsid) do
      {:ok, document} ->
        include_block(
          permission,
          PermissionSets.set_display(document, lang),
          document,
          selected_scopes
        )

      # PAR already resolved this set, so the page is only ever here while
      # the answer changed under the request; the include's own sentence is
      # what such a page falls back to.
      {:error, _reason} ->
        checkbox(permission, escape(Permission.describe(permission)), selected_scopes)
    end
  end

  # The set's own title is the checkbox label, its detail sits under it, and
  # the granular permissions it expands to are folded away until asked for:
  # the specification wants them visible without making every consent page
  # scroll for a page and a half. The label carries only the checkbox and its
  # text; a details block inside one would make opening it tick the box.
  defp include_block(permission, display, document, selected_scopes) do
    items =
      permission
      |> PermissionSets.expand(document)
      |> Enum.map(&Permission.describe/1)
      |> Enum.map_join("\n", &"<li>#{escape(&1)}</li>")

    serialized = Permission.serialize(permission)
    value = escape(serialized)
    checked = checked_attr(serialized, selected_scopes)

    "<li><label><input type=\"checkbox\" name=\"#{@scopes_field}\" value=\"#{value}\"#{checked}> " <>
      "#{escape(display.title)}</label>" <>
      "<p>#{escape(display.detail)}</p>" <>
      "<details><summary>#{gettext("What this set grants")}</summary><ul>#{items}</ul></details>" <>
      "<p>#{escape(Permission.describe(permission))}</p></li>"
  end

  defp checkbox(permission, label_html, selected_scopes) do
    serialized = Permission.serialize(permission)
    value = escape(serialized)
    checked = checked_attr(serialized, selected_scopes)

    "<li><label><input type=\"checkbox\" name=\"#{@scopes_field}\" value=\"#{value}\"#{checked}> " <>
      "#{label_html}</label></li>"
  end

  defp checked_attr(_serialized, :all), do: " checked"

  defp checked_attr(serialized, selected_scopes) do
    if MapSet.member?(selected_scopes, serialized), do: " checked", else: ""
  end
end
