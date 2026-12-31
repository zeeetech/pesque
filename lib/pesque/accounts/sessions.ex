defmodule Pesque.Accounts.Sessions do
  @moduledoc false

  import Ecto.Query

  alias Pesque.Accounts.AppPassword
  alias Pesque.Accounts.RefreshToken
  alias Pesque.Accounts.Tokens
  alias Pesque.Accounts.User
  alias Pesque.Accounts.Users
  alias Pesque.Base32
  alias Pesque.Password
  alias Pesque.Repo

  def verify_login(identifier, password) do
    case find_by_identifier(identifier) do
      nil ->
        Password.dummy_verify()
        :error

      user ->
        if Password.verify(password, user.password_hash), do: {:ok, user}, else: :error
    end
  end

  def verify_session_credentials(identifier, password, auth_factor_token \\ nil) do
    case find_by_identifier(identifier) do
      nil ->
        Password.dummy_verify()
        :error

      user ->
        if Password.verify(password, user.password_hash) do
          verify_email_auth_factor(user, auth_factor_token)
        else
          case verify_app_password(user.did, password) do
            %AppPassword{} = app_password -> {:ok, user, app_password}
            nil -> :error
          end
        end
    end
  end

  def verify_email_factor(%User{} = user, token), do: verify_email_auth_factor(user, token)

  # A correct account password is not the whole login when email 2FA is on.
  # The code is an ordinary :email token bound to the account and its current
  # address; spending it is conditional, so two logins racing with one code
  # produce one session and one refusal. An app password never reaches this
  # path: it is a separate credential and bypasses the factor by design.

  defp verify_email_auth_factor(%User{email_auth_factor: false} = user, _token) do
    {:ok, user, nil}
  end

  defp verify_email_auth_factor(%User{} = user, token) do
    with {:ok, row} <- Tokens.fetch(:email, token, user.did),
         true <- row.email == user.email,
         :ok <- Tokens.spend(row) do
      {:ok, user, nil}
    else
      _ ->
        _ = Users.request_email_confirmation(user)
        {:error, :auth_factor_required}
    end
  end

  # One sha256 and one indexed lookup, not a walk over argon2 verifies: the
  # password is a server-generated secret of the same entropy class as a
  # refresh jti, and an unauthenticated wrong guess already paid the argon2
  # of the account check. The second clause turns a non-binary password (only
  # reachable from a direct caller; the controller guards it) into an :error
  # rather than a raise.

  defp verify_app_password(did, password) when is_binary(did) and is_binary(password) do
    Repo.get_by(AppPassword, did: did, password_hash: AppPassword.hash_password(did, password))
  end

  defp verify_app_password(_did, _password), do: nil

  def create_app_password(%User{did: did}, name, privileged)
      when is_binary(name) and is_boolean(privileged) do
    password = random_app_password()

    attrs = %{
      did: did,
      name: name,
      password_hash: AppPassword.hash_password(did, password),
      privileged: privileged
    }

    case AppPassword.changeset(attrs) |> Repo.insert() do
      {:ok, row} ->
        {:ok,
         %{
           name: row.name,
           password: password,
           privileged: row.privileged,
           created_at: row.inserted_at
         }}

      {:error, changeset} ->
        cond do
          app_password_name_taken?(changeset) -> {:error, :app_password_name_taken}
          changeset.errors[:name] -> {:error, :app_password_name_required}
          true -> {:error, :app_password_not_created}
        end
    end
  end

  def create_app_password(%User{}, _name, _privileged), do: {:error, :app_password_name_required}

  # unique_constraint([:did, :name]) puts its error under the first field of
  # the list, so the taken check looks at both keys. The (did, password_hash)
  # constraint surfaces the same way and is a collision too, though a random
  # password makes reaching it a curiosity rather than a path.

  defp app_password_name_taken?(changeset) do
    Enum.any?([:did, :name], fn field ->
      case Keyword.get(changeset.errors, field) do
        {_msg, opts} when is_list(opts) -> opts[:constraint] == :unique
        _ -> false
      end
    end)
  end

  # Reference parity, xxxx-xxxx-xxxx-xxxx: 80 bits of entropy in four
  # dash-separated groups. The dashes make it recognizable to humans and
  # clients, but the server never branches on the format; login hashes
  # whatever string arrives.

  defp random_app_password do
    :crypto.strong_rand_bytes(10)
    |> Base32.encode()
    |> String.split(~r/.{4}/, include_captures: true, trim: true)
    |> Enum.join("-")
  end

  def list_app_passwords(did) when is_binary(did) do
    Repo.all(
      from p in AppPassword, where: p.did == ^did, order_by: [desc: p.inserted_at, desc: p.id]
    )
  end

  def revoke_app_password(%User{did: did}, name) when is_binary(name) do
    {:ok, _} =
      Repo.transaction(fn ->
        Repo.delete_all(from p in AppPassword, where: p.did == ^did and p.name == ^name)

        Repo.delete_all(
          from t in RefreshToken, where: t.did == ^did and t.app_password_name == ^name
        )
      end)

    :ok
  end

  def revoke_app_password(%User{}, _name), do: {:error, :app_password_name_required}

  def issue_session(did, opts \\ [])

  def issue_session(did, opts) do
    app_password = Keyword.get(opts, :app_password)
    now = System.system_time(:second)
    secret = Pesque.Secret.get()

    access =
      Pesque.Token.sign(
        %{
          "scope" => session_scope(app_password),
          "sub" => did,
          "iat" => now,
          "exp" => now + Pesque.Token.access_ttl_seconds()
        },
        secret
      )

    jti = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    expires_at = DateTime.shift(DateTime.utc_now(), second: Pesque.Token.refresh_ttl_seconds())

    refresh =
      Pesque.Token.sign(
        %{
          "scope" => "com.atproto.refresh",
          "sub" => did,
          "jti" => jti,
          "iat" => now,
          "exp" => now + Pesque.Token.refresh_ttl_seconds()
        },
        secret
      )

    case %{
           jti_hash: RefreshToken.hash_jti(jti),
           did: did,
           expires_at: DateTime.truncate(expires_at, :second),
           app_password_name: app_password && app_password.name
         }
         |> RefreshToken.changeset()
         |> Repo.insert() do
      {:ok, _row} ->
        {:ok, %{access_jwt: access, refresh_jwt: refresh}}

      {:error, _changeset} ->
        {:error, :session_not_issued}
    end
  end

  # The tier ladder, one place: the account password is full access, an app
  # password is the transition:generic grant set the oauth spec defines as
  # the app-password authorization level, and a privileged one is trusted
  # with the account state a password login reaches (minus creating app
  # passwords, which the plug answers with the :full_session requirement,
  # not a grant).

  defp session_scope(nil), do: "com.atproto.access"

  defp session_scope(%AppPassword{privileged: true}), do: "com.atproto.appPassPrivileged"

  defp session_scope(%AppPassword{}), do: "com.atproto.appPass"

  def rotate_session(refresh_jwt) do
    with {:ok, claims} <-
           Pesque.Token.verify(refresh_jwt, Pesque.Secret.get(), "com.atproto.refresh"),
         {:ok, row} <- fetch_live_refresh(claims["jti"]),
         true <- row.did == claims["sub"],
         %User{} = user <- Users.get_user(claims["sub"]),
         {:ok, app_password} <- session_credential(row),
         true <- revoke_live(row),
         {:ok, session} <- issue_session(user.did, app_password: app_password) do
      session = Map.put(session, :email_visible, email_visible?(app_password))
      {:ok, session, user}
    else
      _ -> {:error, :invalid_token}
    end
  end

  defp email_visible?(nil), do: true
  defp email_visible?(%AppPassword{privileged: true}), do: true
  defp email_visible?(%AppPassword{}), do: false

  # The refresh row names the credential the session was opened with. No name
  # is a password-login session; a name whose row is gone is a dead session,
  # not a full one (revoking deletes both rows together, so this is defense,
  # but the failure must fail closed). Re-reading the row also means a
  # privilege edited by an operator propagates at the next rotation.

  defp session_credential(%RefreshToken{app_password_name: nil}), do: {:ok, nil}

  defp session_credential(%RefreshToken{did: did, app_password_name: name}) do
    case Repo.get_by(AppPassword, did: did, name: name) do
      %AppPassword{} = app_password -> {:ok, app_password}
      nil -> {:error, :invalid_token}
    end
  end

  def revoke_session(refresh_jwt) do
    with {:ok, claims} <-
           Pesque.Token.verify(refresh_jwt, Pesque.Secret.get(), "com.atproto.refresh"),
         {:ok, row} <- fetch_live_refresh(claims["jti"]),
         true <- revoke_live(row) do
      :ok
    else
      _ -> {:error, :invalid_token}
    end
  end

  # One resolution for every shape login accepts, so the OAuth login_hint check
  # and the login it guards cannot disagree about what names an account: a did
  # matched exactly, a handle case-insensitively (handles are case-insensitive
  # on the wire), an email as stored. repo_did/1 already owns the did/handle
  # half, so this reuses it rather than growing a second, drifting copy.
  #
  # Two lookups on single-column unique indexes, never one query with an `or`
  # across both columns: that shape raises MultipleResultsError on a string
  # that is one account's handle and another's email, and login is reachable
  # unauthenticated, so the crash is a denial of service rather than a stack
  # trace nobody sees. The handle wins: create_account/3 refuses the collision
  # that would make the order matter, so what is left resolves to the same
  # account on every call. An account_identifiers table would make the
  # collision unrepresentable, but until there is an email-edit path it is
  # not worth a third table.

  defp find_by_identifier(identifier) when is_binary(identifier) do
    identifier = String.trim(identifier)

    case Users.repo_did(identifier) do
      {:ok, did} -> Users.get_user(did)
      {:error, _reason} -> Repo.get_by(User, email: identifier)
    end
  end

  defp find_by_identifier(_identifier), do: nil

  # The identity an account is created with: its topology (mode), its DID
  # method (:web or :plc), its handle, its username, and its DID. Under :web
  # the DID is derived (single mode: the server's own host DID). Under :plc
  # the DID is nil here and is filled in by claim_account/2, which mints it
  # through the directory; until then there is no DID to derive.

  defp fetch_live_refresh(jti) when is_binary(jti) do
    case Repo.get_by(RefreshToken, jti_hash: RefreshToken.hash_jti(jti)) do
      nil ->
        :error

      row ->
        if row.revoked or DateTime.before?(row.expires_at, DateTime.utc_now()) do
          :error
        else
          {:ok, row}
        end
    end
  end

  # Atomic revoke: a concurrent refresh of the same token loses the race
  # instead of both pairs being issued.

  defp revoke_live(row) do
    {count, _} =
      from(t in RefreshToken, where: t.id == ^row.id and t.revoked == false)
      |> Repo.update_all(set: [revoked: true])

    count == 1
  end
end
