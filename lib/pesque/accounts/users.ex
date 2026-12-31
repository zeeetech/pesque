defmodule Pesque.Accounts.Users do
  @moduledoc false

  import Ecto.Query

  alias Pesque.Accounts.AppPassword
  alias Pesque.Accounts.Delivery
  alias Pesque.Accounts.Invites
  alias Pesque.Accounts.RefreshToken
  alias Pesque.Accounts.Token
  alias Pesque.Accounts.Tokens
  alias Pesque.Accounts.User
  alias Pesque.Accounts.WebSession
  alias Pesque.Base32
  alias Pesque.Did
  alias Pesque.EventFrames
  alias Pesque.Events
  alias Pesque.HandleResolver
  alias Pesque.Identity
  alias Pesque.Keys
  alias Pesque.OAuth
  alias Pesque.OAuth.Request, as: OAuthRequest
  alias Pesque.OAuth.Token, as: OAuthToken
  alias Pesque.Password
  alias Pesque.Preferences.Preference
  alias Pesque.Repo
  alias Pesque.RepoServer
  alias Pesque.RepoSupervisor
  alias Pesque.RepoStore
  alias Pesque.Storage

  require Logger

  @deletion_token_ttl_seconds 15 * 60
  @email_token_ttl_seconds 15 * 60

  def empty?, do: not Repo.exists?(User)

  def create_account(handle, email, password, opts \\ []) do
    with {:ok, method} <- account_method(opts),
         {:ok, identity} <- identity_for(handle, method),
         :ok <- check_password(password),
         :ok <- check_email(email),
         :ok <- check_available(identity, email),
         {:ok, account} <- claim_account(identity),
         {:ok, password_hash} <- Password.hash(password) do
      invite_code = Keyword.get(opts, :invite_code)

      with {:ok, user} <-
             insert(
               account.identity,
               email,
               password_hash,
               account.key.pub_multibase,
               invite_code,
               true,
               account.plc_operation
             ) do
        case initialize_local_repo(user.did) do
          :ok ->
            {:ok, user}

          {:error, reason} ->
            cleanup_failed_creation(account.identity, user.did, invite_code)
            {:error, reason}
        end
      end
    end
  end

  # entries/1 confirms the initial handler ran; metadata distinguishes a
  # completed genesis from one whose existing retry is still pending.

  defp initialize_local_repo(did) do
    with {:ok, pid} <- RepoSupervisor.ensure_started(did) do
      try do
        case RepoServer.entries(pid) do
          entries when is_map(entries) ->
            if genesis_metadata_present?(did), do: :ok, else: {:error, :genesis_pending}

          {:error, reason} ->
            {:error, reason}

          other ->
            {:error, other}
        end
      catch
        :exit, reason -> {:error, reason}
      end
    end
  end

  defp genesis_metadata_present?(did) do
    Enum.all?(["commit:", "root:", "rev:"], fn prefix ->
      case RepoStore.get_meta(prefix <> did) do
        value when is_binary(value) and value != "" -> true
        _ -> false
      end
    end)
  end

  # A created row whose genesis never completed is torn down in the same order
  # it was built: the repo process first, so nothing can rewrite what the
  # transaction deletes. The key is removed only after the row and its claim
  # are gone, except under single mode, where the key is the host's own.

  defp cleanup_failed_creation(identity, did, invite_code) do
    _ = RepoServer.stop(did)

    result =
      Repo.transaction(
        fn ->
          RepoStore.delete_repo_data!(did)
          Repo.delete_all(from u in User, where: u.did == ^did)
          if is_binary(invite_code), do: Invites.release(invite_code, did)
        end,
        mode: :immediate
      )

    case result do
      {:ok, _} ->
        cleanup_claimed_keys(identity)

      {:error, reason} ->
        Logger.warning("failed account cleanup did not commit", did: did, reason: inspect(reason))
    end
  end

  defp cleanup_claimed_keys(%{mode: :single, method: :web}), do: :ok
  defp cleanup_claimed_keys(%{did: did}) when is_binary(did), do: Pesque.Plc.Keys.delete(did)
  defp cleanup_claimed_keys(_identity), do: :ok

  # The DID method a new account is minted with. An explicit :identity option
  # wins; otherwise it defaults from the mode: single mode defaults to did:web
  # (the account is the server), multi mode to did:plc (the only method multi
  # supports). PLC is always available; nothing gates it on configuration.

  defp account_method(opts) do
    case Keyword.get(opts, :identity) do
      nil -> {:ok, if(Pesque.mode() == :single, do: :web, else: :plc)}
      method when method in [:web, :plc] -> {:ok, method}
      _other -> {:error, :invalid_identity}
    end
  end

  def create_imported_account(handle, email, password, did, opts \\ []) do
    with :ok <- check_import_did(did),
         :ok <- check_password(password),
         :ok <- check_email(email),
         {:ok, identity} <- imported_identity_for(handle, did),
         :ok <- check_available(identity, email),
         {:ok, key} <- claim_key(identity),
         {:ok, password_hash} <- Password.hash(password) do
      insert(
        identity,
        email,
        password_hash,
        key.pub_multibase,
        Keyword.get(opts, :invite_code),
        false,
        nil
      )
    end
  end

  # ATProto account migration is a PLC identity operation. did:web cannot be
  # moved to another PDS, so accepting it here would build an account whose
  # identity cannot complete the migration flow.

  defp check_import_did("did:plc:" <> rest) when rest != "", do: :ok

  defp check_import_did(_did), do: {:error, :invalid_did}

  # A handle under the server's own domain is resolved here, so it takes the
  # local derivation with no network. A foreign handle has no local username and
  # is proved by resolving it to the imported DID before the identity is built.
  # A foreign handle is only meaningful where accounts have their own DIDs: under
  # single the account is the server, and admitting one would be a
  # second account in a mode that serves one.
  #
  # An import always brings an existing did:plc, so the local branch builds the
  # identity with the :plc method before the imported DID replaces the nil one.

  defp imported_identity_for(handle, did) do
    cond do
      local_handle?(handle) ->
        with {:ok, identity} <- identity_for(handle, :plc), do: put_import_did(identity, did)

      Pesque.mode() == :multi ->
        with {:ok, identity} <- foreign_handle_identity(handle, did, nil),
             :ok <- HandleResolver.verify(identity.handle, did) do
          {:ok, identity}
        end

      true ->
        {:error, :disallowed_handle}
    end
  end

  # The identity_for/2 struct carries the DID this server would derive for the
  # handle (nil under :plc). An import replaces it with the caller's, so the row,
  # the key file and every check below are about the imported identity and not
  # the local one.

  defp put_import_did(identity, did), do: {:ok, %{identity | did: did}}

  # A foreign handle's stored spelling comes from the resolver, which settles
  # the syntax without the local-domain requirement. There is no local path
  # label behind it, so the username is nil; a did:plc document is keyed by the
  # stored DID and does not need one. An import is always a did:plc.

  defp foreign_handle_identity(handle, did, username) do
    with {:ok, normalized} <- HandleResolver.normalize(handle) do
      {:ok,
       %{mode: Pesque.mode(), method: :plc, did: did, handle: normalized, username: username}}
    end
  end

  # A handle this server resolves without the network, by the shape each mode
  # mints: single serves the primary bare handle domain as its one account,
  # while multi serves any configured bare domain or a label under one.

  defp local_handle?(handle) when is_binary(handle) do
    normalized = handle |> String.trim() |> String.downcase()

    case Pesque.mode() do
      :single ->
        normalized == Pesque.handle_domain()

      :multi ->
        Enum.any?(Pesque.handle_domains(), fn domain ->
          normalized == domain or String.ends_with?(normalized, "." <> domain)
        end)
    end
  end

  defp local_handle?(_handle), do: false

  defp check_email(email) when is_binary(email), do: :ok

  defp check_email(_email), do: {:error, :email_required}

  def get_user(did), do: Repo.get_by(User, did: did)

  def repo_active?(did) when is_binary(did) do
    match?(%User{active: true}, get_user(did))
  end

  def repo_active?(_did), do: false

  def deactivated_dids do
    Repo.all(from u in User, where: u.active == false, select: u.did) |> MapSet.new()
  end

  def hosted_dids(limit, offset) do
    Repo.all(
      from u in User,
        order_by: [asc: u.did],
        limit: ^limit,
        offset: ^offset,
        select: u.did
    )
  end

  def hosted_dids do
    Repo.all(from u in User, order_by: [asc: u.did], select: u.did)
  end

  def did_document_for(%User{} = user), do: {:ok, document(user)}

  def did_document_for(username) do
    with {:ok, username} <- Did.normalize_username(username),
         [%User{} = user] <- Repo.all(from u in User, where: u.username == ^username) do
      {:ok, document(user)}
    else
      _ -> {:error, :not_found}
    end
  end

  def repo_did(identifier) when is_binary(identifier) do
    identifier = String.trim(identifier)

    # Matched exactly, not case-folded: a DID is case-sensitive and did:web
    # percent-encodes as uppercase, so folding turns %3A into %3a and matches
    # nothing. Also never re-derived from the live config: the port the
    # server runs on today would decide whether an account created yesterday
    # is reachable at all. Only stored rows match.
    lookup =
      if String.starts_with?(identifier, "did:") do
        [did: identifier]
      else
        [handle: String.downcase(identifier)]
      end

    case Repo.get_by(User, lookup) do
      %User{did: did} -> {:ok, did}
      nil -> {:error, :not_found}
    end
  end

  def repo_did(_identifier), do: {:error, :invalid_identifier}

  def authorize_write(%User{active: true, did: did}, repo) do
    case repo_did(repo) do
      {:ok, ^did} -> :ok
      _ -> {:error, :wrong_repo}
    end
  end

  def authorize_write(%User{}, _repo), do: {:error, :account_deactivated}

  def deactivate_account(%User{} = user) do
    with {:ok, _user} <- set_active(user, false) do
      Events.emit_account(user.did, :deactivated)
      {:ok, user.did}
    end
  end

  def activate_account(%User{} = user) do
    with :ok <- verify_identity(user),
         {:ok, _user} <- set_active(user, true) do
      announce_active(user.did)
      {:ok, user.did}
    end
  end

  def announce_active(did) when is_binary(did) do
    case Events.emit_account_and_sync(did) do
      {:ok, _frames} ->
        :ok

      {:error, {:sync_failed, reason}} ->
        Logger.warning("repo sync on activation failed", did: did, reason: inspect(reason))

      {:error, reason} ->
        Logger.warning("activation events failed", did: did, reason: inspect(reason))
    end

    :ok
  end

  def reset_password(%User{} = user, password), do: apply_reset(user, password, fn -> :ok end)

  def reset_password_with_token(token, password) when is_binary(token) do
    with {:ok, row} <- Tokens.fetch(:reset_password, token),
         %User{} = user <- get_user(row.did) do
      apply_reset(user, password, fn -> Tokens.spend(row) end)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_token}
    end
  end

  def reset_password_with_token(_token, _password), do: {:error, :invalid_token}

  # The write both reset flows share. `spend` is the code's conditional update
  # for the token flow and a no-op for the direct one; either way it runs
  # inside the same transaction as the write, so a code is never consumed by a
  # reset that did not land.

  defp apply_reset(%User{} = user, password, spend) do
    with :ok <- check_password(password),
         {:ok, password_hash} <- Password.hash(password) do
      result =
        Repo.transaction(fn ->
          with :ok <- spend.() do
            case update_password(user, password_hash) do
              {:ok, _row} -> revoke_sessions(user.did)
              {:error, reason} -> Repo.rollback(reason)
            end
          else
            :invalid_token -> Repo.rollback(:invalid_token)
          end
        end)

      case result do
        {:ok, :ok} ->
          Logger.info("password reset", did: user.did)
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp update_password(user, password_hash) do
    case User.password_changeset(user, password_hash) |> Repo.update() do
      {:ok, updated} -> {:ok, updated}
      {:error, _changeset} -> {:error, :account_not_updated}
    end
  end

  # Sessions are dead the moment their rows are: a refresh token whose row is
  # gone fails the lookup, and an OAuth token marked revoked fails its own.
  # Both tables are keyed by DID, so one pass each is the whole teardown.

  defp revoke_sessions(did) do
    Repo.delete_all(from t in RefreshToken, where: t.did == ^did)
    Repo.delete_all(from s in WebSession, where: s.did == ^did)
    _ = OAuth.revoke_all(did)
    :ok
  end

  def request_email_confirmation(%User{} = user), do: issue_email_token(user)

  def confirm_email(%User{} = user, email, token) do
    with :ok <- check_email(email),
         :ok <- check_confirmation_address(user, email),
         {:ok, row} <- Tokens.fetch(:email, token, user.did) do
      result =
        Repo.transaction(fn ->
          with :ok <- Tokens.spend(row) do
            case User.email_confirmed_changeset(user) |> Repo.update() do
              {:ok, _updated} -> :ok
              {:error, _changeset} -> Repo.rollback(:account_not_updated)
            end
          else
            :invalid_token -> Repo.rollback(:invalid_token)
          end
        end)

      case result do
        {:ok, :ok} ->
          Logger.info("email confirmed", did: user.did)
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def request_email_update(%User{email_confirmed_at: nil}), do: {:ok, %{token_required: false}}

  def request_email_update(%User{} = user) do
    with {:ok, issued} <- issue_email_token(user),
         do: {:ok, Map.put(issued, :token_required, true)}
  end

  def update_email(user, email, token, email_auth_factor \\ nil)

  # The official client enables the email factor by sending the current,
  # already-confirmed address with emailAuthFactor: true. That is not an email
  # change, so it needs no update token and must leave the confirmation alone.

  def update_email(%User{} = user, email, _token, true) do
    with :ok <- check_email(email),
         :ok <- check_email_auth_factor_enable(user, email),
         {:ok, updated} <- enable_email_auth_factor(user, email) do
      Logger.info("email auth factor enabled", did: updated.did)
      {:ok, updated}
    end
  end

  # Disabling the factor is a security-relevant write for a confirmed address,
  # so it follows the same token requirement as moving the address. The same
  # confirmed address keeps its confirmation; only the factor changes.

  def update_email(%User{} = user, email, token, false) do
    with :ok <- check_email(email),
         :ok <- check_email_change(user, email),
         {:ok, requirement} <- update_email_requirement(user, token) do
      write_email_update(user, email, requirement, false)
    end
  end

  def update_email(%User{} = user, email, token, nil) do
    with :ok <- check_email(email),
         :ok <- check_email_change(user, email),
         {:ok, requirement} <- update_email_requirement(user, token) do
      write_email_update(user, email, requirement, nil)
    end
  end

  def update_email(%User{}, _email, _token, _email_auth_factor) do
    {:error, :invalid_email_auth_factor}
  end

  defp write_email_update(%User{} = user, email, requirement, false) do
    if email == user.email do
      write_email_auth_factor_with_token(user, false, requirement)
    else
      write_email_change(user, email, requirement)
    end
  end

  defp write_email_update(%User{} = user, email, requirement, nil) do
    write_email_change(user, email, requirement)
  end

  defp write_email_change(%User{} = user, email, requirement) do
    result =
      Repo.transaction(fn ->
        with :ok <- spend_update_token(requirement) do
          case User.email_changeset(user, email) |> Repo.update() do
            {:ok, updated} -> updated
            {:error, changeset} -> Repo.rollback(email_change_error(changeset))
          end
        else
          :invalid_token -> Repo.rollback(:invalid_token)
        end
      end)

    case result do
      {:ok, updated} ->
        Logger.info("email updated", did: updated.did)
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp write_email_auth_factor_with_token(%User{} = user, false, requirement) do
    result =
      Repo.transaction(fn ->
        with :ok <- spend_update_token(requirement) do
          case User.email_auth_factor_changeset(user, false) |> Repo.update() do
            {:ok, updated} -> updated
            {:error, _changeset} -> Repo.rollback(:account_not_updated)
          end
        else
          :invalid_token -> Repo.rollback(:invalid_token)
        end
      end)

    case result do
      {:ok, updated} ->
        Logger.info("email auth factor disabled", did: updated.did)
        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The guard and write are one statement: a concurrent email change cannot
  # slip between them and leave the new, unconfirmed address requiring 2FA.
  defp enable_email_auth_factor(%User{} = user, email) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {count, _} =
      from(u in User,
        where: u.did == ^user.did and u.email == ^email and not is_nil(u.email_confirmed_at)
      )
      |> Repo.update_all(set: [email_auth_factor: true, updated_at: now])

    case count do
      1 -> {:ok, get_user(user.did)}
      0 -> {:error, :email_auth_factor_requires_verified_email}
    end
  end

  defp check_email_auth_factor_enable(
         %User{email: email, email_confirmed_at: confirmed_at},
         email
       )
       when not is_nil(confirmed_at),
       do: :ok

  defp check_email_auth_factor_enable(_user, _email),
    do: {:error, :email_auth_factor_requires_verified_email}

  # A confirmed address means the request must carry a code minted to it; an
  # unconfirmed one needs none. `nil` is the "no code" the transaction spends
  # as a no-op, so the two cases run one path.

  defp update_email_requirement(%User{email_confirmed_at: nil}, _token), do: {:ok, nil}

  defp update_email_requirement(%User{} = user, token) when is_binary(token) and token != "" do
    case Tokens.fetch(:email, token, user.did) do
      {:ok, %{email: email} = row} ->
        if email == user.email, do: {:ok, row}, else: {:error, :invalid_token}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp update_email_requirement(%User{}, _token), do: {:error, :token_required}

  defp spend_update_token(nil), do: :ok

  defp spend_update_token(row), do: Tokens.spend(row)

  # The request's email has to be the account's own, or the confirm names an
  # address this account does not have. That is an InvalidEmail, not a wrong
  # token: an input shape is wrong, and the code is left unspent so a correct
  # retry still works.

  defp check_confirmation_address(%User{email: email}, email), do: :ok

  defp check_confirmation_address(_user, _email), do: {:error, :invalid_email}

  # The new address must not be another account's handle: the create path keeps
  # that collision out and a move would reintroduce it. The unique index on the
  # email column covers one address belonging to one account; this covers the
  # address being another account's handle.

  defp check_email_change(%User{} = user, email) do
    if Repo.exists?(from u in User, where: u.did != ^user.did and u.handle == ^email) do
      {:error, :email_taken}
    else
      :ok
    end
  end

  defp email_change_error(changeset) do
    if email_taken?(changeset), do: :email_taken, else: :account_not_updated
  end

  def request_password_reset(%User{} = user), do: issue_password_reset(user)

  def request_password_reset(email) when is_binary(email) do
    case Repo.get_by(User, email: email) do
      %User{} = user -> issue_password_reset(user)
      nil -> :ok
    end
  end

  defp issue_password_reset(%User{did: did} = user) do
    case Tokens.issue(:reset_password, did, @email_token_ttl_seconds) do
      {:ok, issued} ->
        Delivery.deliver(user, :reset_password, issued)

      {:error, _reason} ->
        {:error, :token_failed}
    end
  end

  # The one issuer both email request endpoints call. The code is bound to the
  # account's current address, which is what both confirmEmail and updateEmail
  # prove control of.

  defp issue_email_token(%User{did: did, email: email} = user) do
    case Tokens.issue(:email, did, @email_token_ttl_seconds, email) do
      {:ok, issued} ->
        Delivery.deliver(user, :email, issued)

      {:error, _reason} ->
        {:error, :token_failed}
    end
  end

  # A did:plc account is activated only once the directory's document names
  # this server as its PDS, or every client resolves the account away from
  # here. A did:web account's document is served and derived here, so there
  # is nothing to fetch.

  defp verify_identity(%User{did: "did:plc:" <> _} = user), do: Pesque.Plc.verify_pds(user.did)

  defp verify_identity(%User{}), do: :ok

  defp set_active(%User{} = user, active) do
    case User.active_changeset(user, active) |> Repo.update() do
      {:ok, updated} -> {:ok, updated}
      {:error, _changeset} -> {:error, :account_not_updated}
    end
  end

  def resolve_handle(handle) when is_binary(handle) do
    case Repo.get_by(User, handle: String.downcase(String.trim(handle))) do
      %User{did: did} -> {:ok, did}
      nil -> {:error, :not_found}
    end
  end

  def resolve_handle(_handle), do: {:error, :invalid_handle}

  def handle_available?(handle) when is_binary(handle) do
    # The mode default method, so a multi handle is checked as the did:plc it
    # would be minted as (never triggering the multi did:web refusal).
    method = if Pesque.mode() == :single, do: :web, else: :plc

    case identity_for(handle, method) do
      {:ok, identity} -> check_available(identity, nil) == :ok
      {:error, _reason} -> false
    end
  end

  def handle_available?(_handle), do: false

  def handle_suggestions(handle, email \\ nil) do
    case local_label(handle) do
      {:ok, label, domain} ->
        taken = String.downcase(String.trim(handle))

        label
        |> candidates(domain, email)
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.reject(fn {candidate, _method} -> candidate == taken end)
        |> Enum.filter(fn {candidate, _method} -> handle_available?(candidate) end)
        |> Enum.take(5)
        |> Enum.map(fn {candidate, method} -> %{"handle" => candidate, "method" => method} end)

      :error ->
        []
    end
  end

  # Only a handle under this server's own domain has local variants worth
  # offering; a foreign handle is registered as-is or not at all.

  defp local_label(handle) when is_binary(handle) do
    with {:ok, label, domain} <- split_local_handle(handle),
         {:ok, _username} <- Did.normalize_username(label) do
      {:ok, label, domain}
    end
  end

  defp local_label(_handle), do: :error

  defp split_local_handle(handle) when is_binary(handle) do
    normalized = handle |> String.trim() |> String.downcase()

    Pesque.handle_domains()
    |> Enum.sort_by(&String.length/1, :desc)
    |> Enum.find_value(:error, fn domain ->
      case String.split(normalized, ".", parts: 2) do
        _ when normalized == domain -> {:ok, nil, domain}
        [label, ^domain] -> {:ok, label, domain}
        _other -> false
      end
    end)
  end

  defp split_local_handle(_handle), do: :error

  defp candidates(label, domain, email) do
    email_candidates(email, domain) ++ numbered(label, domain) ++ suffixed(label, domain)
  end

  defp email_candidates(email, domain) when is_binary(email) do
    case String.split(email, "@", parts: 2) do
      [local, _domain] ->
        normalized = local |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")
        if normalized == "", do: [], else: [{normalized <> "." <> domain, "email"}]

      _ ->
        []
    end
  end

  defp email_candidates(_email, _domain), do: []

  defp numbered(label, domain) do
    for _ <- 1..3,
        do: {label <> Integer.to_string(:rand.uniform(90) + 10) <> "." <> domain, "generated"}
  end

  defp suffixed(label, domain) do
    for _ <- 1..3 do
      suffix = Base32.encode(:crypto.strong_rand_bytes(3))
      {label <> suffix <> "." <> domain, "generated"}
    end
  end

  def update_handle(%User{} = user, handle) do
    with {:ok, identity} <- update_handle_identity(user, handle),
         :ok <- check_reclaimable(identity, user),
         :ok <- require_handle_points_here(user, identity),
         {:ok, operation} <- update_plc_operation(user, identity.handle),
         {:ok, updated} <- write_handle(user, identity.handle, operation) do
      Events.emit_identity(updated.did, updated.handle)
      {:ok, updated}
    end
  end

  # A foreign handle is only reachable for a did:plc account: a did:web
  # account's handle is derived from the local domain and its document served
  # here, so a foreign handle would name a document this server does not own.

  defp update_handle_identity(%User{did: "did:plc:" <> _} = user, handle) do
    if local_handle?(handle) do
      identity_for(handle, :plc)
    else
      foreign_handle_identity(handle, user.did, user.username)
    end
  end

  defp update_handle_identity(%User{}, handle), do: identity_for(handle, :web)

  # The handle has to already resolve to this account before the PLC operation
  # publishes it, otherwise a directory that accepted the operation would name a
  # handle this server's own resolution does not, and the row would be the only
  # place the two disagree. Checked before the operation, not after, so a refused
  # check leaves the directory untouched. A local handle is resolved by this
  # server and a did:web document is served here, so neither needs the check.

  defp require_handle_points_here(%User{did: "did:plc:" <> _} = user, %{handle: handle}) do
    if local_handle?(handle), do: :ok, else: HandleResolver.resolves_to?(handle, user.did)
  end

  defp require_handle_points_here(%User{}, _identity), do: :ok

  # The PLC operation is written before the row. If the directory refuses it
  # nothing local moves, so the handle this server resolves never disagrees
  # with the handle the DID document claims.

  defp update_plc_operation(%User{did: "did:plc:" <> _} = user, handle),
    do: Pesque.Plc.update_handle(user, handle)

  defp update_plc_operation(%User{}, _handle), do: {:ok, nil}

  defp write_handle(user, handle, operation) do
    overrides =
      if operation,
        do: %{handle: handle, plc_operation: operation},
        else: %{handle: handle}

    case User.handle_changeset(user, overrides) |> Repo.update() do
      {:ok, updated} -> {:ok, updated}
      {:error, _changeset} -> {:error, :handle_not_available}
    end
  end

  # The account's own rows do not count as taken, and the cross-column check
  # create_account/4 makes is kept: a handle that is another account's email
  # would make login unable to say which account a string means.

  defp check_reclaimable(identity, %User{did: did}) do
    taken =
      Repo.exists?(from u in User, where: u.did != ^did, where: u.handle == ^identity.handle)

    shadowed =
      Repo.exists?(from u in User, where: u.did != ^did, where: u.email == ^identity.handle)

    if taken or shadowed, do: {:error, :handle_not_available}, else: :ok
  end

  def describe_deletion(%User{did: did} = user) do
    %{
      user: user,
      key_path: Keys.path(did),
      kem_key_path: Keys.kem_path(did),
      rotation_key_path: Pesque.Plc.Keys.rotation_path(did),
      blob_dir: Path.join(Storage.blobs_dir(), Storage.digest_name(did)),
      record_count: RepoStore.record_count(did),
      block_count: RepoStore.block_count(did),
      event_count: RepoStore.event_count(did),
      spaces: Pesque.Space.Store.account_deletion_summary(did)
    }
  end

  def request_account_delete(%User{} = user) do
    with {:ok, issued} <- Tokens.issue(:account_delete, user.did, @deletion_token_ttl_seconds) do
      Delivery.deliver(user, :account_delete, issued)
    end
  end

  def delete_account(%User{} = user, did, password, token) do
    with :ok <- check_did(user, did),
         :ok <- check_account_password(user, password),
         {:ok, row} <- Tokens.fetch(:account_delete, token, user.did) do
      purge(user, row)
    end
  end

  defp check_did(%User{did: did}, did), do: :ok

  defp check_did(_user, _did), do: {:error, :wrong_account_did}

  # Through Password.verify/2, so a delete is a gated hash like every other one
  # on a request path: deleteAccount carries no rate limit, and an ungated verify
  # here is 64 MiB per request bought with nothing. The non-binary password is
  # answered there too, so no second clause is needed.

  defp check_account_password(%User{password_hash: hash}, password) do
    if Password.verify(password, hash), do: :ok, else: {:error, :invalid_password}
  end

  defp purge(user, token_row) do
    result =
      Repo.transaction(
        fn ->
          with :ok <- Tokens.spend(token_row) do
            RepoStore.delete_repo_data!(user.did)
            Pesque.Space.Store.delete_account_space_data!(user.did)
            Repo.delete_all(from t in RefreshToken, where: t.did == ^user.did)
            Repo.delete_all(from s in WebSession, where: s.did == ^user.did)
            Repo.delete_all(from t in Token, where: t.did == ^user.did)
            Repo.delete_all(from p in AppPassword, where: p.did == ^user.did)
            Repo.delete_all(from t in OAuthToken, where: t.did == ^user.did)
            Repo.delete_all(from r in OAuthRequest, where: r.did == ^user.did)
            Repo.delete_all(from p in Preference, where: p.did == ^user.did)
            Repo.delete!(user)

            seq = RepoStore.claim_event_seq()
            frame = EventFrames.account(seq, user.did, :deleted)
            RepoStore.insert_event!(user.did, seq, frame)
            frame
          else
            :invalid_token -> Repo.rollback(:invalid_token)
          end
        end,
        mode: :immediate
      )

    case result do
      {:ok, frame} ->
        RepoServer.stop(user.did)
        _ = Events.broadcast(frame)
        remove_files(user.did)
        Logger.info("account deleted", did: user.did)
        {:ok, user.did}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The blobs row is gone with the rest, so the bytes are unreachable already;
  # removing the directory is what stops them outliving the account on disk.

  defp remove_files(did) do
    _ = Pesque.Plc.Keys.delete(did)

    _ =
      did
      |> then(&Path.join(Storage.blobs_dir(), Storage.digest_name(&1)))
      |> File.rm_rf()

    :ok
  end

  defp identity_for(handle, method) when is_binary(handle) do
    case Pesque.mode() do
      :single -> single_account(handle, method)
      :multi -> multi_account(handle, method)
    end
  end

  defp identity_for(_handle, _method), do: {:error, :invalid_handle}

  # A single-mode account is the server itself when it is did:web (one
  # identity), or a did:plc held by the same operator when it is :plc (two
  # identities: the server's host did:web and the account's did:plc). Either
  # way the handle is the bare handle domain and the username is nil.

  defp single_account(handle, method) do
    if String.downcase(String.trim(handle)) == String.downcase(Identity.handle()) do
      did = if method == :web, do: Identity.did(), else: nil
      {:ok, %{mode: :single, method: method, did: did, handle: Identity.handle(), username: nil}}
    else
      {:error, :handle_not_under_domain}
    end
  end

  # The handles this server mints accounts under are a configured bare domain
  # or `label.<handle_domain>`, so a lookalike domain or a different depth is
  # one this server does not host. That is a different
  # answer from "taken", and `:handle_not_under_domain` keeps the two apart: the
  # operator gets told which, instead of a single sentence guessing between
  # them. A label that fails the handle syntax is `:invalid_handle` for the same
  # reason. Nothing here checks the database, so a taken handle and an unhosted
  # one are distinguishable before any row is read.
  #
  # Multi accounts are always did:plc, so the DID is nil until the mint fills
  # it in. A request for did:web under multi is refused: multi-user did:web
  # needs a subdomain DID per account, a distinct topology this server does not
  # serve.

  defp multi_account(handle, :web), do: multi_web_refusal(handle)

  defp multi_account(handle, :plc) do
    handle = String.downcase(String.trim(handle))

    with {:ok, label, _domain} <- split_local_handle(handle),
         {:ok, username} <- normalize_account_label(label) do
      {:ok, %{mode: :multi, method: :plc, did: nil, handle: handle, username: username}}
    else
      {:error, _reason} -> {:error, :invalid_handle}
      _other -> {:error, :handle_not_under_domain}
    end
  end

  defp normalize_account_label(nil), do: {:ok, nil}
  defp normalize_account_label(label), do: Did.normalize_username(label)

  defp multi_web_refusal(handle) when is_binary(handle) do
    # Validate the handle shape first so a malformed handle still answers
    # :invalid_handle / :handle_not_under_domain rather than the method refusal.
    case split_local_handle(handle) do
      {:ok, label, _domain} ->
        case normalize_account_label(label) do
          {:ok, _username} -> {:error, :web_not_supported_under_multi}
          {:error, _reason} -> {:error, :invalid_handle}
        end

      _other ->
        {:error, :handle_not_under_domain}
    end
  end

  # A binary rather than a `password || ""` fallback into byte_size/1: a
  # non-string is a malformed request, not a raise, and byte_size/1 on a list
  # raises before anything downstream gets the chance to answer 400 for it.

  defp check_password(password) when is_binary(password) do
    if byte_size(password) < 8, do: {:error, :password_too_short}, else: :ok
  end

  defp check_password(_password), do: {:error, :password_too_short}

  # single has exactly one account and it is the server, so a
  # second attempt is an existing server rather than a taken handle.
  #
  # An identifier is a handle or an email, so a string in one column can
  # collide with a string in the other and leave login unable to say which
  # account it means; create_account/3 refuses both directions, and the
  # comparison is exact because that is the one find_by_identifier/1 makes.
  #
  # The DID is compared only when present: a did:plc account's DID is nil until
  # the mint fills it in, and pinning nil into `==` raises in Ecto. The handle
  # is always present and is the unique key that matters before the mint.

  defp check_available(%{mode: mode} = identity, email) do
    taken =
      Repo.exists?(from u in User, where: u.handle == ^identity.handle) or
        (identity.did != nil and Repo.exists?(from u in User, where: u.did == ^identity.did))

    if taken do
      {:error, if(mode == :single, do: :account_exists, else: :handle_not_available)}
    else
      check_identifier(identity, email)
    end
  end

  # A cross-column collision check: one account's handle must not become
  # another's email. Ecto refuses to build `== nil` from a pin, so each side
  # is compared only when present; email is NOT NULL on the users table.

  defp check_identifier(identity, email) do
    cond do
      email != nil and Repo.exists?(from u in User, where: u.handle == ^email) ->
        {:error, :email_taken}

      identity.handle != nil and
          Repo.exists?(from u in User, where: u.email == ^identity.handle) ->
        {:error, :handle_not_available}

      true ->
        :ok
    end
  end

  # A did:web account claims a key. Under single it is the server's own host
  # DID, whose key was created at boot, so the boot key is claimed (claiming a
  # second one would sign with a key the host document does not carry). There
  # is no PLC operation for a did:web account.

  defp claim_account(%{method: :web} = identity) do
    with {:ok, key} <- claim_key(identity) do
      case Keys.ensure_kem(identity.did) do
        {:ok, _kem} ->
          {:ok, %{identity: identity, key: key, plc_operation: nil}}

        {:error, _reason} ->
          if identity.mode == :multi, do: Keys.delete(identity.did)
          {:error, :key_unavailable}
      end
    end
  end

  # A did:plc account is minted by the directory rather than derived from the
  # hostname, so the key claim and the DID arrive together from Pesque.Plc. This
  # is where the DID that identity_for/2 left nil gets filled in.

  defp claim_account(%{method: :plc} = identity) do
    with {:ok, minted} <- Pesque.Plc.mint(identity.handle) do
      {:ok,
       %{
         identity: %{identity | did: minted.did},
         key: minted.key,
         plc_operation: minted.operation
       }}
    end
  end

  # The single account is the server and publishes the key created at boot,
  # so claiming a second one here would sign with a key the DID document
  # does not carry.

  defp claim_key(%{mode: :single, method: :web} = identity) do
    case Keys.ensure(identity.did) do
      {:ok, key} ->
        {:ok, key}

      {:error, reason} ->
        Logger.error("the server signing key could not be loaded",
          did: identity.did,
          reason: inspect(reason)
        )

        {:error, :key_unavailable}
    end
  end

  defp claim_key(identity) do
    case Keys.create_exclusive(identity.did) do
      {:ok, key} -> {:ok, key}
      {:error, _reason} -> {:error, :handle_not_available}
    end
  end

  # The invite code is claimed inside the transaction that inserts the
  # account, so a code spent on an insert that then failed goes back to being
  # spendable. The frame is announced after that transaction commits: a frame
  # for an account nobody can log into is worse than a late one.

  defp insert(identity, email, password, pub_multibase, invite_code, active, plc_operation) do
    result =
      Repo.transaction(fn ->
        with :ok <- consume_invite(invite_code, identity.did),
             {:ok, user} <-
               insert_user(identity, email, password, pub_multibase, active, plc_operation) do
          user
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, user} ->
        Logger.info("account created", did: user.did, handle: user.handle)
        Events.emit_account(user.did, if(active, do: :activated, else: :deactivated))
        {:ok, user}

      {:error, :invalid_invite_code} ->
        cleanup_claimed_keys(identity)
        {:error, :invalid_invite_code}

      {:error, changeset} ->
        cleanup_claimed_keys(identity)

        cond do
          email_taken?(changeset) -> {:error, :email_taken}
          handle_taken?(changeset) -> {:error, :handle_not_available}
          true -> {:error, :missing_fields}
        end
    end
  end

  defp insert_user(identity, email, password_hash, pub_multibase, active, plc_operation) do
    attrs = %{
      did: identity.did,
      handle: identity.handle,
      username: identity.username,
      pubkey_multibase: pub_multibase,
      email: email,
      password_hash: password_hash,
      plc_operation: plc_operation
    }

    changeset = if active, do: User.changeset(attrs), else: User.import_changeset(attrs)
    Repo.insert(changeset)
  end

  defp consume_invite(nil, _did), do: :ok

  defp consume_invite(code, did), do: Invites.consume(code, did)

  defp email_taken?(changeset) do
    case Keyword.get(changeset.errors, :email) do
      {_msg, opts} when is_list(opts) -> opts[:constraint] == :unique
      _ -> false
    end
  end

  # A lost handle race surfaces as a unique violation on handle or did rather
  # than on email. Usernames repeat legitimately across different domains;
  # the full handle is the unique name.

  defp handle_taken?(changeset) do
    Enum.any?([:handle, :did], fn field ->
      case Keyword.get(changeset.errors, field) do
        {_msg, opts} when is_list(opts) -> opts[:constraint] == :unique
        _ -> false
      end
    end)
  end

  # alsoKnownAs is taken from the row rather than Did.did_document/2's
  # derivation from the username: updateHandle/2 moves the handle and the DID
  # path it is served at does not move with it. A did:plc account's document
  # is published by the directory, so it is keyed by the stored DID.

  defp document(%User{did: "did:plc:" <> _} = user) do
    Did.plc_document(%{
      did: user.did,
      handle: user.handle,
      pub_multibase: user.pubkey_multibase,
      kem_pub_multibase: kem_pub_multibase(user.did),
      endpoint: Pesque.service_endpoint()
    })
  end

  defp document(user) do
    Did.did_document(Pesque.mode(), %{
      username: user.username,
      hostname: Pesque.hostname(),
      port: Pesque.port(),
      handle_domain: Pesque.handle_domain(),
      pub_multibase: user.pubkey_multibase,
      kem_pub_multibase: kem_pub_multibase(user.did),
      endpoint: Pesque.service_endpoint()
    })
    |> Map.put("alsoKnownAs", ["at://" <> user.handle])
  end

  defp kem_pub_multibase(did) do
    case Keys.load_kem(did) do
      {:ok, priv} -> Keys.kem_public_key_multibase(priv)
      {:error, _} -> nil
    end
  end
end
