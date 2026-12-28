defmodule PesqueWeb.Xrpc.SessionController do
  @moduledoc """
  com.atproto.server.*: what this server is, and the session endpoints.

  describeServer and checkAccountStatus are here rather than in a controller
  of their own because the spec puts them in the same namespace and neither
  needs anything the session endpoints do not already have.
  """

  use Phoenix.Controller, formats: [:json]

  plug PesqueWeb.Plugs.Auth, [require: :session] when action in [:get_session, :reserve_kem_key]

  plug PesqueWeb.Plugs.Auth,
       [require: {:account, :email, :manage}]
       when action in [
              :request_email_confirmation,
              :confirm_email,
              :request_email_update,
              :update_email
            ]

  plug PesqueWeb.Plugs.Auth, [require: :service_auth] when action in [:get_service_auth]

  plug PesqueWeb.Plugs.Auth,
       [require: {:account, :status, :manage}]
       when action in [
              :deactivate_account,
              :activate_account
            ]

  plug PesqueWeb.Plugs.Auth,
       [require: :account_management]
       when action in [
              :request_account_delete,
              :delete_account,
              :create_invite_codes,
              :get_account_invite_codes
            ]

  plug PesqueWeb.Plugs.Auth, [require: :full_session] when action in [:create_app_password]

  plug PesqueWeb.Plugs.Auth,
       [require: :app_password_management]
       when action in [
              :list_app_passwords,
              :revoke_app_password
            ]

  plug PesqueWeb.Plugs.RateLimit,
       [bucket: :email_delivery, limit: 3, window: 900_000]
       when action in [
              :request_email_confirmation,
              :request_email_update,
              :request_password_reset
            ]

  plug PesqueWeb.Plugs.RateLimit,
       [bucket: :email_cooldown, limit: 1, window: 60_000]
       when action in [
              :request_email_confirmation,
              :request_email_update,
              :request_password_reset
            ]

  plug PesqueWeb.Plugs.RateLimit,
       [bucket: :write, limit: 600, window: 300_000, scope: :account]
       when action in [
              :request_account_delete,
              :delete_account,
              :deactivate_account,
              :activate_account,
              :create_invite_codes,
              :request_email_confirmation,
              :confirm_email,
              :request_email_update,
              :update_email,
              :create_app_password,
              :revoke_app_password,
              :reserve_kem_key
            ]

  plug PesqueWeb.Plugs.Admin when action in [:create_invite_codes]

  alias Pesque.Accounts
  alias Pesque.Blob
  alias Pesque.DidResolver
  alias Pesque.Identity
  alias Pesque.OAuth.Grants
  alias Pesque.RepoStore
  alias Pesque.ServiceAuth
  alias PesqueWeb.Xrpc
  alias PesqueWeb.Xrpc.Params

  # The first thing every client asks. A server that does not answer it cannot
  # be used by an app that follows the spec, whatever else it implements, so it
  # is deliberately the smallest answer in this controller.
  def describe_server(conn, _params) do
    json(conn, %{
      "did" => Identity.did(),
      "availableUserDomains" => Pesque.handle_domains(),
      "inviteCodeRequired" => Pesque.registration() == :closed,
      "phoneVerificationRequired" => false,
      "blobUploadLimit" => Blob.max_bytes(),
      "links" => links()
    })
  end

  # The documents this server serves itself are placeholders, so they are not
  # advertised: a link a client shows a person as the server's policy has to be
  # one the operator stands behind. Set privacy_policy_url / terms_of_service_url
  # to publish them, or point at a policy hosted elsewhere.
  defp links do
    %{}
    |> put_link("privacyPolicy", Pesque.privacy_policy_url())
    |> put_link("termsOfService", Pesque.terms_of_service_url())
  end

  defp put_link(links, _key, url) when url in [nil, ""], do: links
  defp put_link(links, key, url), do: Map.put(links, key, url)

  # What an AppView asks before it mirrors a repo. `activated` is answered from
  # the row and not from the token, so a deleted account reads as deactivated
  # to a caller holding a session it has not noticed is dead yet.
  def check_account_status(conn, %{"did" => did}) do
    case Accounts.repo_did(did) do
      {:ok, resolved} ->
        json(conn, account_status(resolved))

      {:error, _reason} ->
        json(conn, %{
          "activated" => false,
          "validDid" => true,
          "repoCommit" => nil,
          "repoRev" => nil,
          "repoBlocks" => 0,
          "indexable" => false,
          "cdns" => [],
          "blobDiverged" => false
        })
    end
  end

  def check_account_status(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "did is required")
  end

  # A repo with no commit is a repo nobody has written to, which is not the
  # same as a repo that is not there. `repoCommit` is null in that case and the
  # rest follows from it. `activated` is the account's own state, so a
  # deactivated repo answers false here and in sync.getRepoStatus rather than
  # one saying active and the other not.
  defp account_status(did) do
    active = Accounts.repo_active?(did)

    %{
      "activated" => active,
      "validDid" => true,
      "repoCommit" => RepoStore.get_meta("commit:" <> did),
      "repoRev" => RepoStore.get_meta("rev:" <> did),
      "repoBlocks" => RepoStore.block_count(did),
      "indexable" => active,
      "cdns" => [],
      "blobDiverged" => false
    }
  end

  # The account's own invite codes: the ones the operator earmarked for it via
  # `for_accounts`. The reference returns codes an account created; pesque's
  # codes are created by the operator, so the closest honest mapping is "codes
  # for this account", and one created for nobody is returned to no one. There
  # are no earned invites to create, so createAvailable is accepted and inert.
  def get_account_invite_codes(conn, params) do
    did = conn.assigns.did
    include_used = boolean(params["includeUsed"], true)

    codes =
      did
      |> Accounts.invite_codes_for(include_used: include_used)
      |> Enum.map(&invite_code(&1, did))

    json(conn, %{"codes" => codes})
  end

  # Query parameters arrive as strings, so a boolean is read as one rather than
  # trusted to be a JSON true. The default is the lexicon's.
  defp boolean(nil, default), do: default
  defp boolean("false", _default), do: false
  defp boolean(_value, _default), do: true

  defp invite_code(row, did) do
    %{
      "code" => row.code,
      "available" => max(row.use_count - row.uses, 0),
      "disabled" => false,
      "forAccount" => did,
      "createdBy" => Identity.did(),
      "createdAt" => DateTime.to_iso8601(row.inserted_at),
      "uses" => invite_code_uses(row)
    }
  end

  # One account owns one entry in `used_by`/`used_at`: the table records the
  # last use, not a history, so a code used twice reports the last use alone.
  defp invite_code_uses(%{used_at: nil}), do: []

  defp invite_code_uses(%{used_by: did, used_at: at}),
    do: [%{"usedBy" => did, "usedAt" => DateTime.to_iso8601(at)}]

  # Open registration needs nothing from the caller. Closed registration is
  # invite-only, which is what describeServer already advertises: a code the
  # operator handed out, spent exactly once.
  #
  # The password is checked for being a string here, at the boundary, because
  # it is the one field whose type decides whether a raise escapes: argon2's
  # NIF raises ArgumentError on a non-binary, so {"handle":...,"password":[]}
  # is a 500 here and a 400 there. Under a closed registration that status
  # difference says whether the handle is taken.
  def create_account(conn, %{"password" => password} = params) when is_binary(password) do
    case invite_code(params) do
      {:ok, opts} -> provision(conn, params, opts)
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def create_account(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "handle, email and password are required")
  end

  defp invite_code(params) do
    case Pesque.registration() do
      :open ->
        {:ok, []}

      :closed ->
        case params["inviteCode"] do
          code when is_binary(code) -> {:ok, [invite_code: code]}
          _ -> {:error, :invite_code_required}
        end
    end
  end

  defp provision(conn, %{"did" => did} = params, opts) when is_binary(did) do
    case prove_import(conn, did) do
      :ok -> provision(conn, params, opts, {:imported, did})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  defp provision(conn, params, opts), do: provision(conn, params, opts, :new)

  defp provision(conn, params, opts, :new) do
    case Accounts.create_account(params["handle"], params["email"], params["password"], opts) do
      {:ok, user} -> session_reply(conn, user, true)
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  defp provision(conn, params, opts, {:imported, did}) do
    case Accounts.create_imported_account(
           params["handle"],
           params["email"],
           params["password"],
           did,
           opts
         ) do
      {:ok, user} -> session_reply(conn, user, false)
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  # A DID on createAccount means an account being moved here, and the caller
  # proves control of it with a service-auth JWT signed by the DID's current
  # signing key and naming this server and this method. verify/3 resolves that
  # key from the DID's document and answers the issuer, which has to be the DID
  # being claimed; the DID also has to resolve, or there is no document for the
  # network to move. Nothing is written until all of it holds.
  defp prove_import(conn, did) do
    with {:ok, token} <- bearer_token(conn),
         {:ok, _document} <- resolve_import(did),
         {:ok, issuer} <- verify_import(token),
         true <- issuer == did do
      :ok
    else
      {:error, :unresolvable_did} -> {:error, :unresolvable_did}
      false -> {:error, :wrong_account_did}
      _ -> {:error, :invalid_service_auth}
    end
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] when token != "" -> {:ok, token}
      _ -> {:error, :invalid_service_auth}
    end
  end

  defp verify_import(token) do
    ServiceAuth.verify(token, Identity.did(), "com.atproto.server.createAccount")
  end

  defp resolve_import(did) do
    case DidResolver.resolve(did) do
      {:ok, document} -> {:ok, document}
      {:error, _reason} -> {:error, :unresolvable_did}
    end
  end

  # The session body both provisioning paths answer, differing only in the
  # Accounts call and whether the account is active yet. An imported account is
  # not active until its repo lands, so `active` is the caller's fact to pass.
  defp session_reply(conn, user, active) do
    {:ok, session} = Accounts.issue_session(user.did)

    json(conn, %{
      "accessJwt" => session.access_jwt,
      "refreshJwt" => session.refresh_jwt,
      "handle" => user.handle,
      "did" => user.did,
      "active" => active
    })
  end

  defp put_account_status(body, %{active: true}), do: Map.put(body, "active", true)

  defp put_account_status(body, %{active: false}) do
    body
    |> Map.put("active", false)
    |> Map.put("status", "deactivated")
  end

  defp put_visible_email_state(body, user, %{email_visible: true}),
    do: put_email_state(body, user)

  defp put_visible_email_state(body, _user, _session), do: body

  defp put_email_state(body, user) do
    body
    |> Map.put("email", user.email)
    |> Map.put("emailConfirmed", not is_nil(user.email_confirmed_at))
    |> Map.put("emailAuthFactor", user.email_auth_factor)
  end

  # The guard on the password is the boundary fix for a status-code oracle.
  # Argon2 raises ArgumentError from the NIF on anything that is not a binary,
  # and it only gets there for an identifier a row names: an unknown handle
  # with "password":[] takes the no_user_verify branch and answers 401, while
  # a real handle answers 500. Answered 400 either way, the shape of the
  # request is what separates them now, not whether an account exists.
  def create_session(conn, %{"identifier" => identifier, "password" => password} = params)
      when is_binary(identifier) and is_binary(password) do
    case Accounts.verify_session_credentials(identifier, password, params["authFactorToken"]) do
      {:ok, user, app_password} ->
        {:ok, session} = Accounts.issue_session(user.did, app_password: app_password)

        body =
          %{
            "accessJwt" => session.access_jwt,
            "refreshJwt" => session.refresh_jwt,
            "handle" => user.handle,
            "did" => user.did
          }
          |> put_account_status(user)

        # The email is sensitive account state: a non-privileged app password
        # never sees it, here or in getSession, or the getSession gate would be
        # decorative. `emailConfirmed` rides with the email it describes, the
        # way the lexicon pairs them, so a caller that cannot see the address
        # is not told whether it was confirmed either.
        body =
          if app_password == nil or app_password.privileged do
            put_email_state(body, user)
          else
            body
          end

        json(conn, body)

      {:error, :auth_factor_required} ->
        Xrpc.error(conn, :auth_factor_required)

      :error ->
        Xrpc.error(
          conn,
          401,
          "AuthenticationRequired",
          "invalid identifier or password"
        )
    end
  end

  def create_session(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "identifier and password are required")
  end

  # The refresh token's subject names the account, so the answer is that
  # account's and nobody else's. rotate_session/1 refuses a token whose
  # subject is not an account, so a live token cannot outlive its account.
  def refresh_session(conn, _params) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, session, user} <- Accounts.rotate_session(token) do
      body =
        %{
          "accessJwt" => session.access_jwt,
          "refreshJwt" => session.refresh_jwt,
          "handle" => user.handle,
          "did" => user.did
        }
        |> put_account_status(user)
        |> put_visible_email_state(user, session)

      json(conn, body)
    else
      _ -> Xrpc.error(conn, 401, "InvalidToken", "refresh token is expired or revoked")
    end
  end

  def delete_session(conn, _params) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         :ok <- Accounts.revoke_session(token) do
      json(conn, %{})
    else
      _ -> Xrpc.error(conn, 401, "InvalidToken", "refresh token is expired or revoked")
    end
  end

  def create_invite_codes(conn, params) do
    case Accounts.create_invite_codes(code_count(params), use_count(params), for_accounts(params)) do
      {:ok, groups} -> json(conn, %{"codes" => Enum.map(groups, &group/1)})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  defp group(%{account: account, codes: codes}),
    do: %{"account" => account, "codes" => codes}

  defp code_count(%{"codeCount" => count}), do: count
  defp code_count(_params), do: 1

  defp use_count(%{"useCount" => count}), do: count
  defp use_count(_params), do: nil

  defp for_accounts(%{"forAccounts" => [did | _] = dids}) when is_binary(did), do: dids
  defp for_accounts(_params), do: []

  # App passwords. Creating one names the privilege for every session it will
  # ever open, so it is the account password's to make; listing and revoking
  # are the management a privileged credential itself reaches.
  def create_app_password(conn, %{"name" => name} = params) when is_binary(name) do
    # Only a literal true is privileged: a string "true" from a sloppy client is
    # not a promise this server makes.
    privileged = params["privileged"] == true

    case Accounts.create_app_password(conn.assigns.current_user, name, privileged) do
      {:ok, app_password} ->
        json(conn, %{
          "name" => app_password.name,
          "password" => app_password.password,
          "createdAt" => DateTime.to_iso8601(app_password.created_at),
          "privileged" => app_password.privileged
        })

      {:error, reason} ->
        Xrpc.error(conn, reason)
    end
  end

  def create_app_password(conn, _params),
    do: Xrpc.error(conn, 400, "InvalidRequest", "a name is required")

  def list_app_passwords(conn, _params) do
    passwords =
      for row <- Accounts.list_app_passwords(conn.assigns.did) do
        %{
          "name" => row.name,
          "createdAt" => DateTime.to_iso8601(row.inserted_at),
          "privileged" => row.privileged
        }
      end

    json(conn, %{"passwords" => passwords})
  end

  def revoke_app_password(conn, %{"name" => name}) when is_binary(name) do
    :ok = Accounts.revoke_app_password(conn.assigns.current_user, name)
    json(conn, %{})
  end

  def revoke_app_password(conn, _params),
    do: Xrpc.error(conn, 400, "InvalidRequest", "a name is required")

  # Configured delivery carries the confirmation code to the account holder;
  # `pesque account token --purpose email` is the operator fallback. The
  # lexicon declares no output, so the answer is the empty object.
  def request_email_confirmation(conn, _params) do
    case Accounts.request_email_confirmation(conn.assigns.current_user) do
      {:ok, _issued} -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def confirm_email(conn, %{"email" => email, "token" => token})
      when is_binary(email) and is_binary(token) do
    case Accounts.confirm_email(conn.assigns.current_user, email, token) do
      :ok -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def confirm_email(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "email and token are required")
  end

  # Whether updateEmail needs a code, and if so, the code itself: minted when
  # the current address is confirmed. The answer is the lexicon's
  # `tokenRequired`.
  def request_email_update(conn, _params) do
    case Accounts.request_email_update(conn.assigns.current_user) do
      {:ok, %{token_required: required}} -> json(conn, %{"tokenRequired" => required})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def update_email(conn, %{"email" => email} = params) when is_binary(email) do
    case Accounts.update_email(
           conn.assigns.current_user,
           email,
           params["token"],
           params["emailAuthFactor"]
         ) do
      {:ok, _user} -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def update_email(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "email is required")
  end

  # The requester is anonymous, so the code is never answered in the body: it is
  # delivered and mintable through `pesque account token --purpose password-reset`, and the answer is
  # the empty object whether or not the address has an account here. The lexicon
  # declares no output, and saying "sent" for an address with no account is what
  # keeps the endpoint from being an account oracle.
  def request_password_reset(conn, %{"email" => email}) when is_binary(email) do
    case Accounts.request_password_reset(email) do
      {:error, :email_not_sent} -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
      _issued_or_miss -> json(conn, %{})
    end
  end

  def request_password_reset(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "email is required")
  end

  def reset_password(conn, %{"token" => token, "password" => password})
      when is_binary(token) and is_binary(password) do
    case Accounts.reset_password_with_token(token, password) do
      :ok -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def reset_password(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "token and password are required")
  end

  # The lexicon has this token delivered by email and answers an empty object.
  # There is no mail here, so it is answered in the body: a token that was
  # recorded and never delivered would make the account undeletable.
  def request_account_delete(conn, _params) do
    case Accounts.request_account_delete(conn.assigns.current_user) do
      {:ok, %{token: token, expires_at: expires_at}} ->
        json(conn, %{"token" => token, "expiresAt" => DateTime.to_iso8601(expires_at)})

      {:error, reason} ->
        Xrpc.error(conn, reason)
    end
  end

  def delete_account(conn, %{"did" => did, "password" => password, "token" => token}) do
    case Accounts.delete_account(conn.assigns.current_user, did, password, token) do
      {:ok, _did} -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def delete_account(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "did, password and token are required")
  end

  # Deactivation stops writes and announces itself; the repo itself stays, so
  # activateAccount can bring it back and a mirror can still ask what happened.
  #
  # deleteAfter is a recommendation about how long to hold the account, and
  # nothing here acts on it. Scheduling a deletion from it would be a second
  # way to destroy an account, next to the two-step flow deleteAccount already
  # is, and the wrong one to get wrong.
  def deactivate_account(conn, _params) do
    case Accounts.deactivate_account(conn.assigns.current_user) do
      {:ok, _did} -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def activate_account(conn, _params) do
    case Accounts.activate_account(conn.assigns.current_user) do
      {:ok, _did} -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  # A token for another service to accept, proving this account to it. The
  # account is the authenticated one and its key does the signing, so the
  # token says nothing the account's DID document does not already say.
  #
  # The token itself is never logged, and neither is the failure: a rejected
  # audience is a caller mistake and the reason is already in the body.
  def get_service_auth(conn, params) do
    case ServiceAuth.mint(conn.assigns.did, params["aud"], opts(params)) do
      {:ok, token} -> json(conn, %{"token" => token})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  # exp is an integer in the lexicon and arrives as query-string text. Only a
  # string that is entirely digits becomes one; anything else is passed through
  # untouched so ServiceAuth answers BadExpiration for it rather than this
  # module deciding what a number is.
  defp opts(params) do
    [exp: parse_exp(params["exp"]), lxm: params["lxm"]]
  end

  defp parse_exp(nil), do: nil

  defp parse_exp(exp) when is_binary(exp) do
    case Params.int(exp) do
      :error -> exp
      n -> n
    end
  end

  defp parse_exp(exp), do: exp

  def get_session(conn, _params) do
    user = conn.assigns.current_user

    # The email is the account holder's to grant, not the method's to leak: a
    # token whose grants do not name it gets the session without it, which the
    # lexicon marks as not required. `emailConfirmed` rides with the email.
    reply =
      %{
        "handle" => user.handle,
        "did" => user.did
      }
      |> put_account_status(user)

    reply =
      if Grants.email_visible?(conn.assigns.grants) do
        put_email_state(reply, user)
      else
        reply
      end

    json(conn, reply)
  end

  # reserveKemKey is called by a logged-in account or a migration/space
  # client. The KEM key belongs to the authenticated DID, so a did in the
  # request may only name that same account.
  def reserve_kem_key(conn, params) do
    did = conn.assigns.did

    case params["did"] do
      did_or_nil when did_or_nil in [nil, did] ->
        reserve_kem_key_for(conn, did)

      _other ->
        Xrpc.error(conn, 400, "InvalidRequest", "did does not match authenticated account")
    end
  end

  defp reserve_kem_key_for(conn, did) do
    case Pesque.Keys.ensure_kem(did) do
      {:ok, %{did_key: did_key}} ->
        json(conn, %{"kemKey" => did_key})

      {:error, _reason} ->
        Xrpc.error(conn, 500, "InternalServerError", "failed to reserve KEM key")
    end
  end
end
