defmodule PesqueWeb.AccountHTML do
  @moduledoc """
  The browser account surface: sign-in, password recovery and the signed-in
  pages for identity, security and connected apps.

  Like `PesqueWeb.PageHTML` and `PesqueWeb.SignupHTML`, each page is a pure
  function of its assigns. The controller owns the work; this module only
  turns the result into escaped HTML.
  """

  use Gettext, backend: PesqueWeb.Gettext

  import PesqueWeb.HTML, only: [arrow_icon: 0, escape: 1]

  @doc "The sign-in form, or the email verification challenge after a password."
  def login(assigns) do
    if assigns[:two_factor] do
      login_two_factor(assigns)
    else
      login_password(assigns)
    end
  end

  defp login_password(assigns) do
    """
    <div class="narrow">
      <section class="hero">
        <p class="eyebrow">#{gettext("// account")}</p>
        <h1>#{gettext("sign in")}</h1>
        <p class="pitch">#{gettext("Open the account area with the account's main password.")}</p>
      </section>
      #{error_notice(assigns[:error])}
      <form class="consent" method="post" action="/account/login">
        #{csrf_field(assigns[:csrf_token])}
        <div class="field">
          <label for="identifier">#{gettext("name or email")}</label>
          <input id="identifier" name="identifier" type="text" autocomplete="username" autocapitalize="none" spellcheck="false" value="#{escape(assigns[:identifier] || "")}" required>
        </div>
        <div class="field">
          <label for="password">#{gettext("password")}</label>
          <input id="password" name="password" type="password" autocomplete="current-password" required>
        </div>
        <p class="hint"><a class="inline" href="/account/forgot-password">#{gettext("forgot password?")} #{arrow_icon()}</a></p>
        <div class="actions">
          <button class="btn primary" type="submit">#{gettext("sign in")}</button>
        </div>
      </form>
    </div>
    """
  end

  defp login_two_factor(assigns) do
    """
    <div class="narrow">
      <section class="hero">
        <p class="eyebrow">#{gettext("// account")}</p>
        <h1>#{gettext("verification code")}</h1>
        <p class="pitch">#{gettext("Enter the verification code sent to the account's email.")}</p>
      </section>
      #{error_notice(assigns[:error])}
      <form class="consent" method="post" action="/account/login">
        #{csrf_field(assigns[:csrf_token])}
        <div class="field">
          <label for="auth_factor_token">#{gettext("verification code")}</label>
          <input id="auth_factor_token" name="auth_factor_token" type="text" autocomplete="one-time-code" inputmode="text" required>
        </div>
        <div class="actions">
          <button class="btn primary" type="submit">#{gettext("verify")}</button>
        </div>
      </form>
    </div>
    """
  end

  @doc "The form that asks where to send a password reset code."
  def forgot_password(assigns) do
    """
    <div class="narrow">
      <section class="hero">
        <p class="eyebrow">#{gettext("// account")}</p>
        <h1>#{gettext("forgot password")}</h1>
        <p class="pitch">#{gettext("Enter the account's email. If it matches an account, a reset code is sent there.")}</p>
      </section>
      #{error_notice(assigns[:error])}
      <form class="consent" method="post" action="/account/forgot-password">
        #{csrf_field(assigns[:csrf_token])}
        <div class="field">
          <label for="email">#{gettext("email")}</label>
          <input id="email" name="email" type="email" autocomplete="email" value="#{escape(assigns[:email] || "")}" required>
        </div>
        <div class="actions">
          <button class="btn primary" type="submit">#{gettext("send reset code")}</button>
          <a class="btn" href="/account/login">#{gettext("back to sign in")}</a>
        </div>
      </form>
    </div>
    """
  end

  @doc "The form that spends a password reset code."
  def reset_password(assigns) do
    """
    <div class="narrow">
      <section class="hero">
        <p class="eyebrow">#{gettext("// account")}</p>
        <h1>#{gettext("reset password")}</h1>
        <p class="pitch">#{gettext("Choose a new password for the account. The code in the email is used once.")}</p>
      </section>
      #{error_notice(assigns[:error])}
      <form class="consent" method="post" action="/account/reset-password">
        #{csrf_field(assigns[:csrf_token])}
        <input type="hidden" name="token" value="#{escape(assigns[:token] || "")}">
        <div class="field">
          <label for="password">#{gettext("new password")}</label>
          <input id="password" name="password" type="password" autocomplete="new-password" minlength="8" required>
          <p class="hint">#{gettext("At least 8 characters.")}</p>
        </div>
        <div class="actions">
          <button class="btn primary" type="submit">#{gettext("reset password")}</button>
          <a class="btn" href="/account/login">#{gettext("back to sign in")}</a>
        </div>
      </form>
    </div>
    """
  end

  @doc "The signed-in overview: identity, handle, data and account lifecycle."
  def overview(assigns) do
    user = assigns[:user] || %{}
    csrf_token = assigns[:csrf_token]
    handle_domains = list(assigns[:handle_domains])
    handle = value(user, :handle) || ""
    selected_domain = assigns[:handle_domain] || domain_of(handle, handle_domains)
    handle_fixed = fixed_handle?(assigns[:handle_fixed], user)

    """
    <div class="account">
      #{account_header(user, csrf_token, :overview)}
      #{flash_notice(assigns[:flash])}
      #{error_notice(assigns[:error])}
      <section class="hero">
        <p class="eyebrow">#{gettext("// account")}</p>
        <h1>#{gettext("overview")}</h1>
        <p class="pitch">#{gettext("The identity this server hosts, the name it answers to and the data it keeps.")}</p>
      </section>
      <div class="account-panels">
        #{identity_window(user)}
        #{handle_window(handle, handle_domains, selected_domain, handle_fixed, csrf_token)}
      </div>
      <section class="facts">
        <h2 class="head"><span class="sl">/</span>#{gettext("data")}</h2>
        <p class="pitch">#{gettext("Download a complete CAR archive of the account's repository.")}</p>
        <div class="cta">
          <a class="btn" href="/account/export" download>#{gettext("download data (.car)")} #{arrow_icon()}</a>
        </div>
      </section>
      #{invite_codes_section(assigns[:invite_codes])}
      #{danger_section(user, csrf_token)}
    </div>
    """
  end

  @doc "The signed-in security page: email, email verification and password."
  def security(assigns) do
    user = assigns[:user] || %{}
    csrf_token = assigns[:csrf_token]

    """
    <div class="account">
      #{account_header(user, csrf_token, :security)}
      #{flash_notice(assigns[:flash])}
      #{error_notice(assigns[:error])}
      <section class="hero">
        <p class="eyebrow">#{gettext("// account")}</p>
        <h1>#{gettext("security")}</h1>
        <p class="pitch">#{gettext("Keep the account's email and password under the account owner's control.")}</p>
      </section>
      <div class="account-panels">
        #{email_window(user, csrf_token)}
        #{email_factor_window(user, csrf_token)}
        #{password_window(csrf_token)}
      </div>
    </div>
    """
  end

  @doc "The signed-in apps page: OAuth sessions and app passwords."
  def apps(assigns) do
    user = assigns[:user] || %{}
    csrf_token = assigns[:csrf_token]

    """
    <div class="account">
      #{account_header(user, csrf_token, :apps)}
      #{flash_notice(assigns[:flash])}
      #{error_notice(assigns[:error])}
      <section class="hero">
        <p class="eyebrow">#{gettext("// account")}</p>
        <h1>#{gettext("apps")}</h1>
        <p class="pitch">#{gettext("Review the apps signed in to this account and the app passwords created for clients.")}</p>
      </section>
      <div class="account-panels">
        #{oauth_window(list(assigns[:sessions]), csrf_token)}
        #{app_password_window(list(assigns[:app_passwords]), assigns[:new_app_password], csrf_token)}
      </div>
    </div>
    """
  end

  defp account_header(user, csrf_token, active_tab) do
    handle = value(user, :handle) || ""
    active? = active?(user)

    """
    <header class="account-bar">
      <div class="account-id">
        <p class="label">@#{escape(handle)}</p>
        <span class="status-pill#{if active?, do: " active", else: ""}">#{escape(status_label(active?))}</span>
      </div>
      <form method="post" action="/account/logout">
        #{csrf_field(csrf_token)}
        <button class="btn" type="submit">#{gettext("log out")}</button>
      </form>
    </header>
    <nav class="subnav" aria-label="#{escape(gettext("account sections"))}">
      #{nav_link("/account", gettext("Overview"), active_tab == :overview)}
      #{nav_link("/account/security", gettext("Security"), active_tab == :security)}
      #{nav_link("/account/apps", gettext("Apps"), active_tab == :apps)}
    </nav>
    """
  end

  defp nav_link(href, label, true) do
    ~s(<a href="#{escape(href)}" aria-current="page">#{escape(label)}</a>)
  end

  defp nav_link(href, label, false), do: ~s(<a href="#{escape(href)}">#{escape(label)}</a>)

  defp identity_window(user) do
    confirmed? = not is_nil(value(user, :email_confirmed_at))
    active? = active?(user)

    """
    <section class="win-frame win-accent" aria-label="#{escape(gettext("identity"))}">
      <div class="win-bar">
        <span class="win-title">#{gettext("identity")}</span>
        <span class="win-ctrl" aria-hidden="true"><span></span><span></span><span></span></span>
      </div>
      <div class="win-body">
        <dl class="win-kv">
          <div><dt>#{gettext("did")}</dt><dd>#{escape(value(user, :did) || "")}</dd></div>
          <div><dt>#{gettext("handle")}</dt><dd>#{escape(value(user, :handle) || "")}</dd></div>
          <div><dt>#{gettext("email")}</dt><dd>#{escape(value(user, :email) || "")}</dd></div>
          <div><dt>#{gettext("email status")}</dt><dd><span class="status-pill#{if confirmed?, do: " active", else: ""}">#{escape(confirmed_label(confirmed?))}</span></dd></div>
          <div><dt>#{gettext("status")}</dt><dd><span class="status-pill#{if active?, do: " active", else: ""}">#{escape(status_label(active?))}</span></dd></div>
        </dl>
      </div>
    </section>
    """
  end

  defp handle_window(handle, handle_domains, selected_domain, true, _csrf_token) do
    domain = selected_domain || domain_of(handle, handle_domains) || ""

    """
    <section class="win-frame" aria-label="#{escape(gettext("handle"))}">
      <div class="win-bar"><span class="win-title">#{gettext("handle")}</span></div>
      <div class="win-body">
        <dl class="win-kv">
          <div><dt>#{gettext("handle")}</dt><dd>@#{escape(handle)}</dd></div>
          <div><dt>#{gettext("handle domain")}</dt><dd>#{escape(domain)}</dd></div>
        </dl>
        <p class="pitch">#{gettext("This account has a fixed did:web host, so its handle cannot be changed here.")}</p>
      </div>
    </section>
    """
  end

  defp handle_window(handle, handle_domains, selected_domain, _handle_fixed, csrf_token) do
    """
    <section class="win-frame" aria-label="#{escape(gettext("handle"))}">
      <div class="win-bar"><span class="win-title">#{gettext("handle")}</span></div>
      <div class="win-body">
        <form class="consent" method="post" action="/account/handle">
          #{csrf_field(csrf_token)}
          <div class="field">
            <label for="handle">#{gettext("name")}</label>
            <input id="handle" name="handle" type="text" autocomplete="username" autocapitalize="none" spellcheck="false" value="#{escape(handle_label(handle, selected_domain, handle_domains))}" required>
          </div>
          <div class="field">
            <label for="handle_domain">#{gettext("handle domain")}</label>
            <select id="handle_domain" name="handle_domain">
              #{domain_options(handle_domains, selected_domain)}
            </select>
          </div>
          <div class="actions">
            <button class="btn primary" type="submit">#{gettext("update handle")}</button>
          </div>
        </form>
      </div>
    </section>
    """
  end

  defp invite_codes_section(codes) do
    codes =
      codes
      |> list()
      |> Enum.map(&invite_code/1)
      |> Enum.reject(&is_nil/1)

    case codes do
      [] ->
        ""

      codes ->
        """
        <section class="facts">
          <h2 class="head"><span class="sl">/</span>#{gettext("invite codes")}</h2>
          <p class="pitch">#{gettext("These codes are read-only here. Share them with people you want to invite.")}</p>
          <ul class="list-rows">
            #{Enum.map_join(codes, "\n", fn code -> "<li><code>#{escape(code)}</code></li>" end)}
          </ul>
        </section>
        """
    end
  end

  defp danger_section(user, csrf_token) do
    """
    <section class="facts danger-zone">
      <h2 class="head"><span class="sl">/</span>#{gettext("danger zone")}</h2>
      #{account_state_controls(user, csrf_token)}
      <details class="disclosure">
        <summary>#{gettext("delete account")}</summary>
        <p class="pitch">#{gettext("Deleting removes the account and its repository. It cannot be undone.")}</p>
        <form class="consent" method="post" action="/account/delete/request">
          #{csrf_field(csrf_token)}
          <div class="actions">
            <button class="btn danger" type="submit">#{gettext("request deletion code")}</button>
          </div>
        </form>
        <form class="consent" method="post" action="/account/delete">
          #{csrf_field(csrf_token)}
          <div class="field">
            <label for="delete_token">#{gettext("deletion code")}</label>
            <input id="delete_token" name="token" type="text" autocomplete="one-time-code" required>
          </div>
          <div class="field">
            <label for="delete_password">#{gettext("password")}</label>
            <input id="delete_password" name="password" type="password" autocomplete="current-password" required>
          </div>
          <div class="actions">
            <button class="btn danger" type="submit">#{gettext("delete account permanently")}</button>
          </div>
        </form>
      </details>
    </section>
    """
  end

  defp account_state_controls(user, csrf_token) do
    if active?(user) do
      """
      <form class="consent" method="post" action="/account/deactivate">
        #{csrf_field(csrf_token)}
        <p class="hint">#{gettext("A deactivated account keeps its data but cannot sign in or publish until it is reactivated.")}</p>
        <div class="actions">
          <button class="btn danger" type="submit">#{gettext("deactivate account")}</button>
        </div>
      </form>
      """
    else
      """
      <p><span class="status-pill">#{gettext("deactivated")}</span></p>
      <p class="pitch">#{gettext("This account is deactivated. Reactivate it to use the account again.")}</p>
      <form class="consent" method="post" action="/account/activate">
        #{csrf_field(csrf_token)}
        <div class="actions">
          <button class="btn primary" type="submit">#{gettext("reactivate account")}</button>
        </div>
      </form>
      """
    end
  end

  defp email_window(user, csrf_token) do
    confirmed? = not is_nil(value(user, :email_confirmed_at))

    """
    <section class="win-frame win-accent" aria-label="#{escape(gettext("email"))}">
      <div class="win-bar"><span class="win-title">#{gettext("email")}</span></div>
      <div class="win-body">
        <dl class="win-kv">
          <div><dt>#{gettext("current email")}</dt><dd>#{escape(value(user, :email) || "")}</dd></div>
          <div><dt>#{gettext("email status")}</dt><dd><span class="status-pill#{if confirmed?, do: " active", else: ""}">#{escape(confirmed_label(confirmed?))}</span></dd></div>
        </dl>
        <details class="disclosure">
          <summary>#{gettext("confirm email")}</summary>
          <p class="hint">#{gettext("Request a code, then enter it to confirm the current address.")}</p>
          <form class="consent" method="post" action="/account/email/confirm/request">
            #{csrf_field(csrf_token)}
            <div class="actions">
              <button class="btn" type="submit">#{gettext("request email confirmation code")}</button>
            </div>
          </form>
          <form class="consent" method="post" action="/account/email/confirm">
            #{csrf_field(csrf_token)}
            <div class="field">
              <label for="email_confirm_token">#{gettext("confirmation code")}</label>
              <input id="email_confirm_token" name="token" type="text" autocomplete="one-time-code" required>
            </div>
            <div class="actions">
              <button class="btn primary" type="submit">#{gettext("confirm email")}</button>
            </div>
          </form>
        </details>
        <details class="disclosure">
          <summary>#{gettext("change email")}</summary>
          <p class="hint">#{gettext("Request a code, then enter the new address and the code.")}</p>
          <form class="consent" method="post" action="/account/email/update/request">
            #{csrf_field(csrf_token)}
            <div class="actions">
              <button class="btn" type="submit">#{gettext("request email change code")}</button>
            </div>
          </form>
          <form class="consent" method="post" action="/account/email/update">
            #{csrf_field(csrf_token)}
            <div class="field">
              <label for="new_email">#{gettext("new email")}</label>
              <input id="new_email" name="email" type="email" autocomplete="email" required>
            </div>
            <div class="field">
              <label for="email_update_token">#{gettext("email change code")}</label>
              <input id="email_update_token" name="token" type="text" autocomplete="one-time-code" required>
            </div>
            <div class="actions">
              <button class="btn primary" type="submit">#{gettext("update email")}</button>
            </div>
          </form>
        </details>
      </div>
    </section>
    """
  end

  defp email_factor_window(user, csrf_token) do
    confirmed? = not is_nil(value(user, :email_confirmed_at))
    enabled? = value(user, :email_auth_factor) == true

    """
    <section class="win-frame win-accent" aria-label="#{escape(gettext("email two-factor"))}">
      <div class="win-bar"><span class="win-title">#{gettext("email two-factor")}</span></div>
      <div class="win-body">
        <dl class="win-kv">
          <div><dt>#{gettext("status")}</dt><dd><span class="status-pill#{if enabled?, do: " active", else: ""}">#{escape(enabled_label(enabled?))}</span></dd></div>
        </dl>
        #{email_factor_controls(user, confirmed?, enabled?, csrf_token)}
      </div>
    </section>
    """
  end

  defp email_factor_controls(_user, false, _enabled?, _csrf_token) do
    """
    <p class="pitch">#{gettext("Confirm the account's email before enabling email two-factor.")}</p>
    """
  end

  defp email_factor_controls(_user, true, true, csrf_token) do
    """
    <form class="consent" method="post" action="/account/email/2fa">
      #{csrf_field(csrf_token)}
      <input type="hidden" name="enabled" value="false">
      <div class="field">
        <label for="two_factor_token">#{gettext("verification code")}</label>
        <input id="two_factor_token" name="token" type="text" autocomplete="one-time-code" required>
      </div>
      <div class="actions">
        <button class="btn danger" type="submit">#{gettext("disable email two-factor")}</button>
      </div>
    </form>
    """
  end

  defp email_factor_controls(_user, true, false, csrf_token) do
    """
    <form class="consent" method="post" action="/account/email/2fa">
      #{csrf_field(csrf_token)}
      <input type="hidden" name="enabled" value="true">
      <div class="actions">
        <button class="btn primary" type="submit">#{gettext("enable email two-factor")}</button>
      </div>
    </form>
    """
  end

  defp password_window(csrf_token) do
    """
    <section class="win-frame win-accent" aria-label="#{escape(gettext("password"))}">
      <div class="win-bar"><span class="win-title">#{gettext("password")}</span></div>
      <div class="win-body">
        <form class="consent" method="post" action="/account/password">
          #{csrf_field(csrf_token)}
          <div class="field">
            <label for="current_password">#{gettext("current password")}</label>
            <input id="current_password" name="current_password" type="password" autocomplete="current-password" required>
          </div>
          <div class="field">
            <label for="new_password">#{gettext("new password")}</label>
            <input id="new_password" name="password" type="password" autocomplete="new-password" minlength="8" required>
            <p class="hint">#{gettext("At least 8 characters.")}</p>
          </div>
          <div class="field">
            <label for="new_password_confirmation">#{gettext("confirm new password")}</label>
            <input id="new_password_confirmation" name="password_confirmation" type="password" autocomplete="new-password" minlength="8" required>
          </div>
          <div class="actions">
            <button class="btn primary" type="submit">#{gettext("change password")}</button>
          </div>
        </form>
      </div>
    </section>
    """
  end

  defp oauth_window(sessions, csrf_token) do
    """
    <section class="win-frame win-accent" aria-label="#{escape(gettext("OAuth apps"))}">
      <div class="win-bar"><span class="win-title">#{gettext("OAuth apps")}</span></div>
      <div class="win-body">
        #{oauth_rows(sessions, csrf_token)}
        #{revoke_all_form(sessions, csrf_token)}
      </div>
    </section>
    """
  end

  defp oauth_rows([], _csrf_token) do
    ~s(<p class="hint">#{gettext("No OAuth apps are signed in to this account.")}</p>)
  end

  defp oauth_rows(sessions, csrf_token) do
    rows =
      Enum.map_join(sessions, "\n", fn session ->
        session_id = value(session, :session_id) || ""
        client_id = value(session, :client_id) || ""
        scope = value(session, :scope) || ""
        inserted_at = value(session, :inserted_at)
        expires_at = value(session, :expires_at)

        """
        <li>
          <dl class="win-kv">
            <div><dt>#{gettext("client ID")}</dt><dd>#{escape(client_id)}</dd></div>
            <div><dt>#{gettext("scope")}</dt><dd>#{escape(scope)}</dd></div>
            <div><dt>#{gettext("connected")}</dt><dd>#{escape(format_time(inserted_at))}</dd></div>
            <div><dt>#{gettext("expiry")}</dt><dd>#{escape(format_time(expires_at))}</dd></div>
          </dl>
          <form method="post" action="/account/oauth/revoke">
            #{csrf_field(csrf_token)}
            <input type="hidden" name="session_id" value="#{escape(session_id)}">
            <button class="btn danger" type="submit">#{gettext("revoke")}</button>
          </form>
        </li>
        """
      end)

    """
    <ul class="list-rows">
      #{rows}
    </ul>
    """
  end

  defp revoke_all_form([], _csrf_token), do: ""

  defp revoke_all_form(_sessions, csrf_token) do
    """
    <form class="consent" method="post" action="/account/oauth/revoke-all">
      #{csrf_field(csrf_token)}
      <div class="actions">
        <button class="btn danger" type="submit">#{gettext("revoke all OAuth sessions")}</button>
      </div>
    </form>
    """
  end

  defp app_password_window(app_passwords, new_app_password, csrf_token) do
    """
    <section class="win-frame win-accent" aria-label="#{escape(gettext("app passwords"))}">
      <div class="win-bar"><span class="win-title">#{gettext("app passwords")}</span></div>
      <div class="win-body">
        <form class="consent" method="post" action="/account/app-passwords">
          #{csrf_field(csrf_token)}
          <div class="field">
            <label for="app_password_name">#{gettext("name")}</label>
            <input id="app_password_name" name="name" type="text" autocomplete="off" required>
          </div>
          <label class="check">
            <input type="checkbox" name="privileged" value="true">
            #{gettext("privileged")}
          </label>
          <div class="actions">
            <button class="btn primary" type="submit">#{gettext("create app password")}</button>
          </div>
        </form>
        #{new_app_password_notice(new_app_password)}
        #{app_password_rows(app_passwords, csrf_token)}
      </div>
    </section>
    """
  end

  defp new_app_password_notice(nil), do: ""

  defp new_app_password_notice(password) when is_binary(password) do
    new_app_password_notice(%{name: "", password: password})
  end

  defp new_app_password_notice(app_password) do
    name = value(app_password, :name)
    password = value(app_password, :password)

    if is_binary(password) and password != "" do
      label = if is_binary(name) and name != "", do: name, else: gettext("new app password")

      """
      <aside class="secret-box" role="status" aria-label="#{escape(gettext("new app password"))}">
        <p class="label">#{escape(label)}</p>
        <code>#{escape(password)}</code>
        <p class="hint">#{gettext("Copy this password now. It will not be shown again.")}</p>
      </aside>
      """
    else
      ""
    end
  end

  defp app_password_rows([], _csrf_token) do
    ~s(<p class="hint">#{gettext("No app passwords have been created.")}</p>)
  end

  defp app_password_rows(app_passwords, csrf_token) do
    rows =
      Enum.map_join(app_passwords, "\n", fn app_password ->
        name = value(app_password, :name) || ""
        privileged? = value(app_password, :privileged) == true
        created_at = value(app_password, :created_at) || value(app_password, :inserted_at)

        """
        <li>
          <div>
            <p class="client">#{escape(name)}</p>
            <span class="chip">#{escape(privilege_label(privileged?))}</span>
            <p class="meta">#{gettext("created")} #{escape(format_time(created_at))}</p>
          </div>
          <form method="post" action="/account/app-passwords/revoke">
            #{csrf_field(csrf_token)}
            <input type="hidden" name="name" value="#{escape(name)}">
            <button class="btn danger" type="submit">#{gettext("revoke")}</button>
          </form>
        </li>
        """
      end)

    """
    <ul class="list-rows">
      #{rows}
    </ul>
    """
  end

  defp flash_notice(flash) do
    case flash_message(flash) do
      message when is_binary(message) and message != "" ->
        ~s(<p class="notice ok" role="status">#{escape(message)}</p>)

      _other ->
        ""
    end
  end

  defp flash_message(:handle_updated), do: gettext("Handle updated.")
  defp flash_message(:account_deactivated), do: gettext("The account is deactivated.")
  defp flash_message(:account_activated), do: gettext("The account is active again.")

  defp flash_message(:account_delete_requested),
    do: gettext("A deletion code was sent to the account's email.")

  defp flash_message(:email_confirmation_sent), do: gettext("A confirmation code was sent.")
  defp flash_message(:email_confirmed), do: gettext("Email confirmed.")
  defp flash_message(:email_update_requested), do: gettext("An email change code was sent.")
  defp flash_message(:email_updated), do: gettext("Email updated. Confirm the new address.")
  defp flash_message(:email_factor_enabled), do: gettext("Email two-factor enabled.")
  defp flash_message(:email_factor_disabled), do: gettext("Email two-factor disabled.")
  defp flash_message(:password_changed), do: gettext("Password changed. Sign in again.")

  defp flash_message(:password_reset),
    do: gettext("Password reset. Sign in with the new password.")

  defp flash_message(:oauth_session_revoked), do: gettext("OAuth session revoked.")
  defp flash_message(:oauth_sessions_revoked), do: gettext("All OAuth sessions revoked.")
  defp flash_message(:app_password_revoked), do: gettext("App password revoked.")

  defp flash_message(flash) when is_binary(flash), do: flash

  defp flash_message(flash) when is_list(flash) do
    Enum.find_value(flash, fn
      value when is_binary(value) -> value
      value -> flash_message(value)
    end)
  end

  defp flash_message(flash) when is_map(flash) do
    Enum.find_value([:ok, :success, :info, "ok", "success", "info"], fn key ->
      case Map.get(flash, key) do
        value when is_binary(value) and value != "" -> value
        value -> flash_message(value)
      end
    end)
  end

  defp flash_message(_flash), do: nil

  defp error_notice(:app_password_not_allowed), do: app_password_not_allowed_notice()
  defp error_notice("app_password_not_allowed"), do: app_password_not_allowed_notice()
  defp error_notice(nil), do: ""

  defp error_notice(error) do
    message = error_message(error)

    if message == "" do
      ""
    else
      ~s(<p class="notice error" role="alert">#{escape(message)}</p>)
    end
  end

  defp app_password_not_allowed_notice do
    message = gettext("App passwords can't sign in here. Use your main account password.")
    ~s(<p class="notice error" role="alert">#{message}</p>)
  end

  defp error_message(nil), do: ""
  defp error_message(""), do: ""
  defp error_message("app_password_not_allowed"), do: error_message(:app_password_not_allowed)
  defp error_message(message) when is_binary(message), do: message

  defp error_message(:app_password_not_allowed),
    do: gettext("App passwords can't sign in here. Use your main account password.")

  defp error_message(:invalid_credentials),
    do: gettext("The name or password is not correct.")

  defp error_message(:invalid_identifier), do: gettext("Enter the account's name or email.")
  defp error_message(:invalid_password), do: gettext("The password is not correct.")

  defp error_message(:invalid_current_password),
    do: gettext("The current password is not correct.")

  defp error_message(:password_too_short),
    do: gettext("The password needs at least 8 characters.")

  defp error_message(:password_mismatch), do: gettext("The passwords do not match.")

  defp error_message(:invalid_auth_factor),
    do: gettext("That verification code is not valid. Try again.")

  defp error_message(:invalid_verification_code),
    do: gettext("That verification code is not valid. Try again.")

  defp error_message(:invalid_token),
    do: gettext("That code is not valid or has expired. Request a new one.")

  defp error_message(:expired_token),
    do: gettext("That code is not valid or has expired. Request a new one.")

  defp error_message(:token_required),
    do: gettext("Enter the code sent to the account's email.")

  defp error_message(:email_required), do: gettext("An email is required.")
  defp error_message(:invalid_email), do: gettext("Enter a valid email address.")
  defp error_message(:email_taken), do: gettext("That email already belongs to another account.")

  defp error_message(:invalid_email_auth_factor),
    do: gettext("The email two-factor setting could not be changed.")

  defp error_message(:email_unconfirmed),
    do: gettext("Confirm the account's email before enabling email two-factor.")

  defp error_message(:invalid_handle),
    do: gettext("Choose a name with letters, numbers or hyphen, and a domain this server offers.")

  defp error_message(:handle_not_available),
    do: gettext("That name is already taken here. Choose another.")

  defp error_message(:app_password_name_required),
    do: gettext("An app password name is required.")

  defp error_message(:app_password_name_taken),
    do: gettext("An app password with that name already exists.")

  defp error_message(:app_password_not_created),
    do: gettext("The app password could not be created. Try again.")

  defp error_message(:oauth_not_revoked),
    do: gettext("The OAuth session could not be revoked. Try again.")

  defp error_message(_error),
    do: gettext("Something went wrong. Check the details and try again.")

  defp csrf_field(csrf_token) do
    ~s(<input type="hidden" name="_csrf_token" value="#{escape(csrf_token || "")}">)
  end

  defp status_label(true), do: gettext("active")
  defp status_label(false), do: gettext("deactivated")

  defp confirmed_label(true), do: gettext("confirmed")
  defp confirmed_label(false), do: gettext("unconfirmed")

  defp enabled_label(true), do: gettext("enabled")
  defp enabled_label(false), do: gettext("disabled")

  defp privilege_label(true), do: gettext("privileged")
  defp privilege_label(false), do: gettext("standard")

  defp fixed_handle?(fixed, _user) when is_boolean(fixed), do: fixed

  defp fixed_handle?(_fixed, user) do
    case value(user, :did) do
      did when is_binary(did) -> String.starts_with?(did, "did:web:")
      _other -> false
    end
  end

  defp active?(user), do: value(user, :active) != false

  defp domain_options(domains, selected_domain) do
    Enum.map_join(domains, "\n", fn domain ->
      selected = if domain == selected_domain, do: " selected", else: ""
      ~s(<option value="#{escape(domain)}"#{selected}>.#{escape(domain)}</option>)
    end)
  end

  defp domain_of(handle, domains) when is_binary(handle) do
    Enum.find(domains, fn domain ->
      is_binary(domain) and String.ends_with?(handle, "." <> domain)
    end)
  end

  defp domain_of(_handle, _domains), do: nil

  defp handle_label(handle, selected_domain, domains) when is_binary(handle) do
    domain = selected_domain || domain_of(handle, domains)

    if is_binary(domain) do
      suffix = "." <> domain

      if String.ends_with?(handle, suffix) do
        binary_part(handle, 0, byte_size(handle) - byte_size(suffix))
      else
        handle
      end
    else
      handle
    end
  end

  defp handle_label(_handle, _selected_domain, _domains), do: ""

  defp invite_code(code) when is_binary(code), do: code

  defp invite_code(row) do
    case value(row, :code) do
      code when is_binary(code) -> code
      _other -> nil
    end
  end

  defp format_time(%DateTime{} = time), do: DateTime.to_iso8601(time)
  defp format_time(%NaiveDateTime{} = time), do: NaiveDateTime.to_iso8601(time)
  defp format_time(time) when is_binary(time), do: time
  defp format_time(_time), do: ""

  defp list(nil), do: []
  defp list(values) when is_list(values), do: values
  defp list(value), do: [value]

  defp value(nil, _key), do: nil

  defp value(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        value

      :error ->
        if is_atom(key), do: Map.get(map, Atom.to_string(key)), else: nil
    end
  end

  defp value(_map, _key), do: nil
end
