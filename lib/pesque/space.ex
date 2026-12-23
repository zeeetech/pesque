defmodule Pesque.Space do
  @moduledoc """
  Domain facade for ATProto Spaces.

  This module implements the Milestone 1 space surface: space lifecycle,
  record CRUD, blob access, and memberspace membership. OAuth scopes are
  checked here, while persistence and policy evaluation are delegated to
  `Pesque.Space.Store` and `Pesque.Space.Policy`.
  """

  alias Pesque.Accounts.Users
  alias Pesque.Blob
  alias Pesque.OAuth.{Grants, Permission}
  alias Pesque.Space.{Archive, Policy, Store, Sync, Uri}
  alias Pesque.Tid

  @type actor :: %{
          did: String.t(),
          grants: [term()] | nil,
          client_id: String.t() | nil,
          auth_kind: :oauth | :space_credential | :space_delegation
        }

  @type error :: {:error, term()}

  @doc false
  defdelegate get_delegation_token(actor, params), to: Sync
  defdelegate get_delegation_token(actor, params, opts), to: Sync

  @doc false
  defdelegate authorize_space_sync(actor, params), to: Sync
  defdelegate authorize_space_sync(actor, params, opts), to: Sync

  @doc false
  defdelegate list_writers(actor, params), to: Sync
  defdelegate list_writers(actor, params, opts), to: Sync

  @doc false
  defdelegate get_latest_commit(actor, params), to: Sync
  defdelegate get_latest_commit(actor, params, opts), to: Sync

  @doc false
  defdelegate get_repo(actor, params), to: Sync
  defdelegate get_repo(actor, params, opts), to: Sync

  @doc false
  defdelegate list_repo_ops(actor, params), to: Sync
  defdelegate list_repo_ops(actor, params, opts), to: Sync

  @doc false
  defdelegate notify_repo_update(actor, params), to: Sync
  defdelegate notify_repo_update(actor, params, opts), to: Sync

  @doc false
  defdelegate notify_space_update(actor, params), to: Sync
  defdelegate notify_space_update(actor, params, opts), to: Sync

  @doc false
  defdelegate confirm_registration(actor, params), to: Sync
  defdelegate confirm_registration(actor, params, opts), to: Sync

  @doc false
  defdelegate notify_credentials_revoked(actor, params), to: Sync
  defdelegate notify_credentials_revoked(actor, params, opts), to: Sync

  @doc false
  defdelegate handle_local_notification(kind, payload), to: Sync

  @doc false
  defdelegate export_repo_star(actor, params), to: Archive
  defdelegate export_repo_star(actor, params, opts), to: Archive

  @doc false
  defdelegate import_repo(actor, archive_binary), to: Archive
  defdelegate import_repo(actor, archive_binary, opts), to: Archive

  @doc false
  defdelegate export_space_meta(actor, params), to: Archive
  defdelegate export_space_meta(actor, params, opts), to: Archive

  @doc false
  defdelegate import_space_meta(actor, archive_binary), to: Archive
  defdelegate import_space_meta(actor, archive_binary, opts), to: Archive

  @doc """
  Creates a space authority by `actor`.

  The optional `:skey` defaults to a fresh TID. Published policy records are
  written as part of the creation when the policy requires publication.
  """
  @spec create_space(actor(), map()) :: {:ok, %{space: String.t()}} | error()
  def create_space(actor, params) do
    space_type = params[:space_type]
    skey = params[:skey] || Tid.next_str()

    with {:ok, ref} <- Uri.new(actor.did, space_type, skey),
         :ok <- ensure_active_host(actor.did),
         :ok <-
           check_scope(actor,
             space_type: ref.space_type,
             authority: actor.did,
             skey: ref.skey,
             manage: [:create]
           ),
         {:ok, policy} <- Policy.normalize(params[:policy]) do
      publish_writes =
        if Policy.publish_policy?(policy) do
          [{:put, Policy.policy_collection(), "self", Policy.policy_record(policy), nil}]
        else
          []
        end

      case Store.create_space(ref, policy, publish_writes) do
        {:ok, _result} -> {:ok, %{space: Uri.format_space(ref)}}
        {:error, _reason} = error -> error
      end
    end
  end

  @doc """
  Returns the policy for a space owned by `actor`.
  """
  @spec get_space(actor(), String.t()) :: {:ok, %{space: term(), policy: map()}} | error()
  def get_space(actor, space_uri) do
    with {:ok, ref} <- Uri.parse_space(space_uri),
         :ok <- ensure_active_host(ref.space_did),
         :ok <- ensure_authority(actor, ref),
         :ok <-
           check_scope(actor,
             space_type: ref.space_type,
             authority: ref.space_did,
             skey: ref.skey,
             action: [:read_self]
           ),
         {:ok, space} <- fetch_active_space(ref) do
      {:ok, %{space: space.space, policy: space.policy}}
    end
  end

  @doc """
  Updates the policy for a space owned by `actor`.

  The update also maintains published policy and memberspace member records.
  """
  @spec update_space(actor(), String.t(), map()) ::
          {:ok, %{space: term(), policy: map()}} | error()
  def update_space(actor, space_uri, policy_input) do
    with {:ok, ref} <- Uri.parse_space(space_uri),
         :ok <- ensure_active_host(ref.space_did),
         :ok <- ensure_authority(actor, ref),
         :ok <-
           check_scope(actor,
             space_type: ref.space_type,
             authority: ref.space_did,
             skey: ref.skey,
             manage: [:update]
           ),
         {:ok, new_policy} <- Policy.normalize(policy_input),
         {:ok, space} <- fetch_active_space(ref) do
      {clear_members, publish_writes} =
        update_publish_writes(ref, space.policy, new_policy)

      case Store.update_space(ref, new_policy,
             clear_members: clear_members,
             publish_writes: publish_writes
           ) do
        {:ok, result} ->
          enqueue_space_update(ref, result)
          {:ok, %{space: result.space, policy: result.policy}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc """
  Deletes a space owned by `actor`.
  """
  @spec delete_space(actor(), String.t()) :: :ok | error()
  def delete_space(actor, space_uri) do
    with {:ok, ref} <- Uri.parse_space(space_uri),
         :ok <- ensure_active_host(ref.space_did),
         :ok <- ensure_authority(actor, ref),
         :ok <-
           check_scope(actor,
             space_type: ref.space_type,
             authority: ref.space_did,
             skey: ref.skey,
             manage: [:delete]
           ) do
      peer_dids = registered_peer_dids(ref)
      space_rev = Store.get_space_rev(ref)
      Sync.revoke_and_notify_peers(ref, peer_dids)

      case Store.delete_space(ref) do
        {:ok, _result} ->
          Sync.enqueue_space_update_notifications(ref, space_rev)
          :ok

        {:error, :space_deleted} ->
          {:error, :space_not_found}

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc """
  Lists spaces belonging to the requesting actor.

  The optional `:type` filters by space type and `:authority` defaults to the
  actor DID.
  """
  @spec list_spaces(actor(), keyword()) ::
          {:ok, %{spaces: [map()], cursor: String.t() | nil}} | error()
  def list_spaces(actor, opts \\ []) do
    type = opts[:type]
    authority = opts[:authority] || actor.did

    with :ok <- validate_optional_type(type),
         :ok <- validate_optional_authority(opts[:authority]),
         :ok <- ensure_list_authority(actor, authority),
         :ok <-
           check_scope(actor,
             space_type: type || "*",
             authority: authority,
             skey: "*",
             action: [:read_self]
           ),
         {:ok, result} <-
           Store.list_spaces(
             authority: authority,
             type: type,
             limit: opts[:limit],
             cursor: opts[:cursor]
           ) do
      spaces =
        Enum.map(result.spaces, fn space ->
          %{space: space.space, policy: space.policy}
        end)

      {:ok, %{spaces: spaces, cursor: result.cursor}}
    end
  end

  @doc """
  Removes a writer from a space owned by `actor`.
  """
  @spec remove_writer(actor(), String.t(), String.t()) ::
          {:ok, %{removed: map() | nil}} | error()
  def remove_writer(actor, space_uri, writer_did) do
    with {:ok, ref} <- Uri.parse_space(space_uri),
         :ok <- ensure_valid_repo(writer_did),
         :ok <- ensure_active_host(ref.space_did),
         :ok <- ensure_authority(actor, ref),
         :ok <-
           check_scope(actor,
             space_type: ref.space_type,
             authority: ref.space_did,
             skey: ref.skey,
             manage: [:update]
           ),
         {:ok, _space} <- Store.get_active_space(ref),
         {:ok, removed} <- Store.remove_writer(ref, writer_did) do
      enqueue_space_update(ref, removed)
      {:ok, %{removed: removed}}
    end
  end

  @doc """
  Creates a record in a space repository.
  """
  @spec create_record(actor(), map()) ::
          {:ok, %{uri: term(), cid: term(), validation_status: term()}} | error()
  def create_record(actor, params) do
    collection = params[:collection]
    rkey = params[:rkey] || Tid.next_str()

    with {:ok, ref} <- Uri.parse_space(params[:space]),
         :ok <- authorize_record_write(actor, ref, params[:repo], collection, rkey),
         :ok <- check_write_scope(actor, ref, collection, :create) do
      case Store.apply_writes(ref, params[:repo], [
             {:create, collection, rkey, params[:record], params[:swap_cid]}
           ]) do
        {:ok, result} ->
          enqueue_space_update(ref, result)
          format_single_write_result(result)

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc """
  Puts a record in a space repository, creating or updating it as needed.
  """
  @spec put_record(actor(), map()) ::
          {:ok, %{uri: term(), cid: term(), validation_status: term()}} | error()
  def put_record(actor, params) do
    collection = params[:collection]
    rkey = params[:rkey]

    with {:ok, ref} <- Uri.parse_space(params[:space]),
         :ok <- require_rkey(rkey),
         :ok <- authorize_record_write(actor, ref, params[:repo], collection, rkey) do
      action =
        if record_exists?(ref, params[:repo], collection, rkey) do
          :update
        else
          :create
        end

      with :ok <- check_write_scope(actor, ref, collection, action) do
        case Store.apply_writes(ref, params[:repo], [
               {:put, collection, rkey, params[:record], params[:swap_cid]}
             ]) do
          {:ok, result} ->
            enqueue_space_update(ref, result)
            format_single_write_result(result)

          {:error, _reason} = error ->
            error
        end
      end
    end
  end

  @doc """
  Deletes a record from a space repository.
  """
  @spec delete_record(actor(), map()) :: :ok | error()
  def delete_record(actor, params) do
    collection = params[:collection]
    rkey = params[:rkey]

    with {:ok, ref} <- Uri.parse_space(params[:space]),
         :ok <- require_rkey(rkey),
         :ok <- authorize_record_write(actor, ref, params[:repo], collection, rkey),
         :ok <- check_write_scope(actor, ref, collection, :delete),
         {:ok, result} <-
           Store.apply_writes(ref, params[:repo], [
             {:delete, collection, rkey, params[:swap_cid]}
           ]) do
      enqueue_space_update(ref, result)
      :ok
    end
  end

  @doc """
  Applies a batch of create, update, and delete writes to a space repository.
  """
  @spec apply_writes(actor(), map()) :: {:ok, %{results: [map()]}} | error()
  def apply_writes(actor, params) do
    writes = params[:writes]
    repo = params[:repo]

    with {:ok, ref} <- Uri.parse_space(params[:space]),
         :ok <- authorize_write_repo_and_space(actor, ref, repo),
         :ok <- validate_writes_shape(writes),
         {:ok, parsed_writes} <- parse_writes(actor, ref, writes),
         {:ok, result} <- Store.apply_writes(ref, repo, parsed_writes) do
      enqueue_space_update(ref, result)
      results = formatted_store_results(result)
      {:ok, %{results: format_apply_results(parsed_writes, results)}}
    end
  end

  @doc """
  Clears records from a space repository while retaining required collections
  for the space authority.
  """
  @spec clear_records(actor(), map()) :: :ok | error()
  def clear_records(actor, params) do
    repo = params[:repo]

    with {:ok, ref} <- Uri.parse_space(params[:space]),
         :ok <- authorize_write_repo_and_space(actor, ref, repo),
         :ok <- check_clear_scope(actor, ref) do
      keep_collections =
        if actor.did == ref.space_did do
          [Policy.policy_collection(), Policy.member_collection()]
        else
          []
        end

      case Store.clear_records(ref, repo, keep_collections) do
        {:ok, result} ->
          enqueue_space_update(ref, result)
          :ok

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc """
  Gets a record from a space repository.
  """
  @spec get_record(actor(), map()) ::
          {:ok, %{uri: term(), cid: term(), value: term()}} | error()
  def get_record(actor, params) do
    collection = params[:collection]
    rkey = params[:rkey]
    repo = params[:repo]

    with {:ok, ref} <- Uri.parse_space(params[:space]),
         :ok <- ensure_valid_collection(collection),
         :ok <- require_rkey(rkey),
         :ok <- authorize_read(actor, ref, repo) do
      case Store.get_record(ref, repo, collection, rkey, params[:cid]) do
        {:ok, record} ->
          {:ok,
           %{
             uri: get_first(record, [:uri, "uri"]),
             cid: get_first(record, [:cid, "cid"]),
             value: get_first(record, [:value, "value"])
           }}

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc """
  Lists records in a collection within a space repository.
  """
  @spec list_records(actor(), map()) ::
          {:ok, %{records: [map()], cursor: String.t() | nil}} | error()
  def list_records(actor, params) do
    collection = params[:collection]
    repo = params[:repo]

    with {:ok, ref} <- Uri.parse_space(params[:space]),
         :ok <- ensure_valid_collection(collection),
         :ok <- authorize_read(actor, ref, repo),
         {:ok, result} <-
           Store.list_records(ref, repo, collection,
             limit: params[:limit],
             cursor: params[:cursor],
             reverse: params[:reverse],
             exclude_values: params[:exclude_values]
           ) do
      {:ok, %{records: result.records, cursor: result.cursor}}
    end
  end

  @doc """
  Gets a blob that is referenced by a space repository.
  """
  @spec get_blob(actor(), map()) :: {:ok, %{bytes: binary(), mime_type: String.t()}} | error()
  def get_blob(actor, params) do
    repo = params[:repo]

    with {:ok, ref} <- Uri.parse_space(params[:space]),
         :ok <- authorize_read(actor, ref, repo),
         {:ok, cid} <- validate_cid(params[:cid]) do
      if Store.blob_in_space?(ref, repo, Pesque.CID.to_string(cid)) do
        case Blob.fetch(repo, cid) do
          {:ok, bytes, mime_type} -> {:ok, %{bytes: bytes, mime_type: mime_type}}
          {:error, :not_found} -> {:error, :blob_not_found}
        end
      else
        {:error, :blob_not_found}
      end
    end
  end

  @doc """
  Lists blobs referenced by a space repository.
  """
  @spec list_blobs(actor(), map()) ::
          {:ok, %{cids: [String.t()], cursor: String.t() | nil}} | error()
  def list_blobs(actor, params) do
    repo = params[:repo]

    with {:ok, ref} <- Uri.parse_space(params[:space]),
         :ok <- authorize_read(actor, ref, repo),
         {:ok, result} <-
           Store.list_blobs(ref, repo, limit: params[:limit], cursor: params[:cursor]) do
      {:ok, %{cids: result.cids, cursor: result.cursor}}
    end
  end

  @doc """
  Replaces the members of a memberspace owned by `actor`.
  """
  @spec put_members(actor(), String.t(), list()) ::
          {:ok, %{removed_writers: [map()]}} | error()
  def put_members(actor, space_uri, members_input) do
    with {:ok, ref} <- Uri.parse_space(space_uri),
         :ok <- ensure_active_host(ref.space_did),
         :ok <- ensure_authority(actor, ref),
         :ok <-
           check_scope(actor,
             space_type: ref.space_type,
             authority: ref.space_did,
             skey: ref.skey,
             manage: [:update]
           ),
         {:ok, space} <- fetch_active_space(ref),
         :ok <- ensure_memberspace(space.policy),
         {:ok, members} <- Policy.normalize_members(members_input),
         {:ok, result} <-
           Store.put_members(ref, members, publish_members: Policy.publish_members?(space.policy)) do
      enqueue_space_update(ref, result)
      removed_writers = format_removed_writers(Map.get(result, :removed_writers))
      {:ok, %{removed_writers: removed_writers}}
    end
  end

  @doc """
  Removes members from a memberspace owned by `actor`.
  """
  @spec remove_members(actor(), String.t(), list()) ::
          {:ok, %{removed_writers: [map()]}} | error()
  def remove_members(actor, space_uri, dids_input) do
    with {:ok, ref} <- Uri.parse_space(space_uri),
         :ok <- ensure_active_host(ref.space_did),
         :ok <- ensure_authority(actor, ref),
         :ok <-
           check_scope(actor,
             space_type: ref.space_type,
             authority: ref.space_did,
             skey: ref.skey,
             manage: [:update]
           ),
         {:ok, space} <- fetch_active_space(ref),
         :ok <- ensure_memberspace(space.policy),
         {:ok, dids} <- validate_member_dids(dids_input),
         {:ok, result} <-
           Store.remove_members(ref, dids, publish_members: Policy.publish_members?(space.policy)) do
      enqueue_space_update(ref, result)
      Sync.revoke_and_notify_peers(ref, dids)
      removed_writers = format_removed_writers(Map.get(result, :removed_writers))
      {:ok, %{removed_writers: removed_writers}}
    end
  end

  @doc """
  Lists members of a memberspace owned by `actor`.
  """
  @spec list_members(actor(), String.t(), keyword()) ::
          {:ok, %{members: [map()], cursor: String.t() | nil}} | error()
  def list_members(actor, space_uri, opts \\ []) do
    with {:ok, ref} <- Uri.parse_space(space_uri),
         :ok <- ensure_active_host(ref.space_did),
         :ok <- ensure_authority(actor, ref),
         :ok <-
           check_scope(actor,
             space_type: ref.space_type,
             authority: ref.space_did,
             skey: ref.skey,
             action: [:read_self]
           ),
         {:ok, space} <- fetch_active_space(ref),
         :ok <- ensure_memberspace(space.policy),
         {:ok, result} <-
           Store.list_members(ref, limit: opts[:limit], cursor: opts[:cursor]) do
      members = Enum.map(result.members, &format_member/1)
      {:ok, %{members: members, cursor: result.cursor}}
    end
  end

  @spec check_scope(actor(), keyword()) ::
          :ok | {:error, {:insufficient_scope, String.t()}}
  @doc false
  def check_scope(actor, opts) do
    case actor_auth_kind(actor) do
      :space_credential ->
        :ok

      :oauth ->
        required = Permission.space_required(opts)
        grants = Map.get(actor, :grants) || []

        if Grants.permits?(grants, required) do
          :ok
        else
          {:error, {:insufficient_scope, Permission.serialize(required)}}
        end
    end
  end

  @spec check_clear_scope(actor(), map()) ::
          :ok | {:error, {:insufficient_scope, String.t()}}
  defp check_clear_scope(actor, ref) do
    case actor_auth_kind(actor) do
      :space_credential ->
        :ok

      :oauth ->
        grants = Map.get(actor, :grants) || []

        delete_required =
          Permission.space_required(
            space_type: ref.space_type,
            authority: ref.space_did,
            skey: ref.skey,
            action: [:delete],
            collection: ["*"]
          )

        manage_required =
          Permission.space_required(
            space_type: ref.space_type,
            authority: ref.space_did,
            skey: ref.skey,
            manage: [:update]
          )

        if Grants.permits?(grants, delete_required) or
             Grants.permits?(grants, manage_required) do
          :ok
        else
          {:error, {:insufficient_scope, Permission.serialize(delete_required)}}
        end
    end
  end

  @spec actor_auth_kind(actor()) :: :oauth | :space_credential
  defp actor_auth_kind(actor) do
    case Map.get(actor, :auth_kind, :oauth) do
      :space_credential -> :space_credential
      _other -> :oauth
    end
  end

  @doc false
  @spec ensure_active_host(String.t()) :: :ok | error()
  def ensure_active_host(space_did) do
    case Users.get_user(space_did) do
      nil -> {:error, :space_not_found}
      %{active: false} -> {:error, :repo_deactivated}
      %{active: true} -> :ok
      _other -> {:error, :space_not_found}
    end
  end

  @spec ensure_authority(actor(), map()) :: :ok | error()
  defp ensure_authority(actor, ref) do
    if actor.did == ref.space_did do
      :ok
    else
      {:error, :not_authorized}
    end
  end

  @spec fetch_active_space(map()) :: {:ok, map()} | error()
  defp fetch_active_space(ref) do
    case Store.get_active_space(ref) do
      {:ok, space} -> {:ok, space}
      {:error, _reason} -> {:error, :space_not_found}
    end
  end

  @spec authorize_read(actor(), map(), String.t()) :: :ok | error()
  defp authorize_read(actor, ref, repo) do
    with :ok <- ensure_valid_repo(repo),
         :ok <- check_read_scope(actor, ref, repo),
         :ok <- authorize_read_space(actor, ref) do
      :ok
    end
  end

  @doc false
  @spec check_read_scope(actor(), map()) :: :ok | error()
  def check_read_scope(actor, ref) do
    action = if actor.did == ref.space_did, do: :read_self, else: :read

    check_scope(actor,
      space_type: ref.space_type,
      authority: ref.space_did,
      skey: ref.skey,
      action: [action]
    )
  end

  @doc false
  @spec check_read_scope(actor(), map(), String.t()) :: :ok | error()
  def check_read_scope(actor, ref, repo) do
    action = if repo == actor.did, do: :read_self, else: :read

    check_scope(actor,
      space_type: ref.space_type,
      authority: ref.space_did,
      skey: ref.skey,
      action: [action]
    )
  end

  @doc false
  @spec authorize_read_space(actor(), map()) :: :ok | error()
  def authorize_read_space(actor, ref) do
    case Users.get_user(ref.space_did) do
      nil ->
        {:error, :space_not_found}

      %{active: false} ->
        {:error, :repo_deactivated}

      %{active: true} ->
        with {:ok, space} <- fetch_active_space(ref),
             :ok <-
               Policy.authorize_read(
                 space.policy,
                 ref.space_did,
                 actor.did,
                 member_lookup: &Store.get_member(ref, &1),
                 client_id: Map.get(actor, :client_id),
                 space_uri: Uri.format_space(ref)
               ) do
          :ok
        end

      _other ->
        {:error, :space_not_found}
    end
  end

  @spec authorize_write_repo_and_space(actor(), map(), String.t()) :: :ok | error()
  defp authorize_write_repo_and_space(actor, ref, repo) do
    with :ok <- ensure_repo(actor, repo),
         :ok <- ensure_active_host(actor.did),
         :ok <- authorize_local_space_write(actor, ref) do
      :ok
    end
  end

  @spec authorize_local_space_write(actor(), map()) :: :ok | error()
  defp authorize_local_space_write(actor, ref) do
    if Users.get_user(ref.space_did) do
      with {:ok, space} <- Store.get_active_space(ref),
           :ok <-
             Policy.authorize_write(
               space.policy,
               ref.space_did,
               actor.did,
               member_lookup: &Store.get_member(ref, &1),
               client_id: Map.get(actor, :client_id),
               space_uri: Uri.format_space(ref)
             ) do
        :ok
      end
    else
      :ok
    end
  end

  @spec authorize_record_write(actor(), map(), String.t(), String.t(), String.t() | nil) ::
          :ok | error()
  defp authorize_record_write(actor, ref, repo, collection, rkey) do
    with :ok <- authorize_write_repo_and_space(actor, ref, repo),
         :ok <- reject_policy_collection(collection),
         :ok <- ensure_valid_collection(collection),
         :ok <- ensure_valid_rkey(rkey) do
      :ok
    end
  end

  @spec check_write_scope(actor(), map(), String.t(), :create | :update | :delete) ::
          :ok | error()
  @doc false
  def check_write_scope(actor, ref, collection, action) do
    check_scope(actor,
      space_type: ref.space_type,
      authority: ref.space_did,
      skey: ref.skey,
      collection: [collection],
      action: [action]
    )
  end

  @spec ensure_repo(actor(), String.t()) :: :ok | error()
  defp ensure_repo(actor, repo) do
    if actor.did == repo do
      :ok
    else
      {:error, :forbidden_repo}
    end
  end

  @spec ensure_valid_repo(term()) :: :ok | error()
  defp ensure_valid_repo(repo) do
    if is_binary(repo) and Uri.valid_did?(repo) do
      :ok
    else
      {:error, :invalid_did}
    end
  end

  @spec reject_policy_collection(term()) :: :ok | error()
  defp reject_policy_collection(collection) do
    if is_binary(collection) and Policy.policy_collection?(collection) do
      {:error, :policy_record_forbidden}
    else
      :ok
    end
  end

  @spec ensure_valid_collection(term()) :: :ok | error()
  defp ensure_valid_collection(collection) do
    if is_binary(collection) and Uri.valid_nsid?(collection) do
      :ok
    else
      {:error, :invalid_collection}
    end
  end

  @spec ensure_valid_rkey(term()) :: :ok | error()
  defp ensure_valid_rkey(nil), do: :ok

  defp ensure_valid_rkey(rkey) do
    if is_binary(rkey) and Uri.valid_rkey?(rkey) do
      :ok
    else
      {:error, :invalid_rkey}
    end
  end

  @spec require_rkey(term()) :: :ok | error()
  defp require_rkey(nil), do: {:error, :invalid_rkey}
  defp require_rkey(rkey), do: ensure_valid_rkey(rkey)

  @spec record_exists?(map(), String.t(), String.t(), String.t()) :: boolean()
  defp record_exists?(ref, writer_did, collection, rkey) do
    case Store.get_record(ref, writer_did, collection, rkey) do
      {:ok, _record} -> true
      {:error, _reason} -> false
    end
  end

  @spec update_publish_writes(map(), map(), map()) :: {boolean(), [tuple()]}
  defp update_publish_writes(ref, old_policy, new_policy) do
    clear_members = Policy.type(old_policy) != Policy.type(new_policy)
    policy_writes = published_policy_writes(ref, old_policy, new_policy)
    member_writes = published_member_writes(ref, old_policy, new_policy, clear_members)
    {clear_members, policy_writes ++ member_writes}
  end

  @spec published_policy_writes(map(), map(), map()) :: [tuple()]
  defp published_policy_writes(ref, old_policy, new_policy) do
    cond do
      Policy.publish_policy?(new_policy) ->
        [{:put, Policy.policy_collection(), "self", Policy.policy_record(new_policy), nil}]

      Policy.publish_policy?(old_policy) and
          record_exists?(ref, ref.space_did, Policy.policy_collection(), "self") ->
        [{:delete, Policy.policy_collection(), "self", nil}]

      true ->
        []
    end
  end

  @spec published_member_writes(map(), map(), map(), boolean()) :: [tuple()]
  defp published_member_writes(ref, old_policy, new_policy, clear_members) do
    members = Store.all_members(ref)
    old_publish? = Policy.publish_members?(old_policy)
    new_publish? = Policy.publish_members?(new_policy)

    cond do
      clear_members and old_publish? ->
        members
        |> Enum.filter(fn member ->
          record_exists?(
            ref,
            ref.space_did,
            Policy.member_collection(),
            member.did
          )
        end)
        |> Enum.map(fn member ->
          {:delete, Policy.member_collection(), member.did, nil}
        end)

      clear_members ->
        []

      not old_publish? and new_publish? ->
        Enum.map(members, fn member ->
          {:put, Policy.member_collection(), member.did,
           Policy.member_record(member.can_read, member.can_write), nil}
        end)

      old_publish? and not new_publish? ->
        members
        |> Enum.filter(fn member ->
          record_exists?(
            ref,
            ref.space_did,
            Policy.member_collection(),
            member.did
          )
        end)
        |> Enum.map(fn member ->
          {:delete, Policy.member_collection(), member.did, nil}
        end)

      true ->
        []
    end
  end

  @spec validate_optional_type(term()) :: :ok | error()
  defp validate_optional_type(nil), do: :ok

  defp validate_optional_type(type) do
    if is_binary(type) and Uri.valid_nsid?(type) do
      :ok
    else
      {:error, :invalid_nsid}
    end
  end

  @spec validate_optional_authority(term()) :: :ok | error()
  defp validate_optional_authority(nil), do: :ok

  defp validate_optional_authority(authority) do
    if is_binary(authority) and Uri.valid_did?(authority) do
      :ok
    else
      {:error, :invalid_did}
    end
  end

  @spec ensure_list_authority(actor(), String.t()) :: :ok | error()
  defp ensure_list_authority(actor, authority) do
    if actor.did == authority do
      :ok
    else
      {:error, :not_authorized}
    end
  end

  @spec validate_writes_shape(term()) :: :ok | error()
  defp validate_writes_shape(writes) do
    cond do
      not is_list(writes) -> {:error, :invalid_request}
      length(writes) > 200 -> {:error, :too_many_writes}
      true -> :ok
    end
  end

  @spec parse_writes(actor(), map(), [map()]) :: {:ok, [tuple()]} | error()
  defp parse_writes(actor, ref, writes) do
    writes
    |> Enum.reduce_while({:ok, []}, fn write, {:ok, parsed} ->
      case parse_write(actor, ref, write) do
        {:ok, parsed_write} -> {:cont, {:ok, [parsed_write | parsed]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      {:error, _reason} = error -> error
    end
  end

  @spec parse_write(actor(), map(), term()) :: {:ok, tuple()} | error()
  defp parse_write(actor, ref, write) when is_map(write) do
    type = get_first(write, [:"$type", "$type"])
    collection = get_first(write, [:collection, "collection"])
    rkey = get_first(write, [:rkey, "rkey"])
    record = get_first(write, [:record, "record"])
    swap_cid = get_first(write, [:swap_cid, :swapCid, "swapCid", "swap_cid"])

    with {:ok, action} <- parse_write_type(type),
         :ok <- reject_policy_collection(collection),
         :ok <- ensure_valid_collection(collection),
         :ok <- validate_write_rkey(action, rkey),
         :ok <- check_write_scope(actor, ref, collection, action) do
      {:ok, build_write(action, collection, rkey, record, swap_cid)}
    end
  end

  defp parse_write(_actor, _ref, _write), do: {:error, :invalid_request}

  @spec parse_write_type(term()) :: {:ok, :create | :update | :delete} | error()
  defp parse_write_type(type) when is_binary(type) do
    cond do
      String.ends_with?(type, "#create") -> {:ok, :create}
      String.ends_with?(type, "#update") -> {:ok, :update}
      String.ends_with?(type, "#delete") -> {:ok, :delete}
      true -> {:error, :invalid_request}
    end
  end

  defp parse_write_type(_type), do: {:error, :invalid_request}

  @spec validate_write_rkey(:create | :update | :delete, term()) :: :ok | error()
  defp validate_write_rkey(:create, nil), do: :ok
  defp validate_write_rkey(:create, rkey), do: ensure_valid_rkey(rkey)
  defp validate_write_rkey(_action, nil), do: {:error, :invalid_rkey}
  defp validate_write_rkey(_action, rkey), do: ensure_valid_rkey(rkey)

  @spec build_write(:create | :update | :delete, String.t(), String.t() | nil, term(), term()) ::
          tuple()
  defp build_write(:create, collection, nil, record, swap_cid) do
    {:create, collection, Tid.next_str(), record, swap_cid}
  end

  defp build_write(:create, collection, rkey, record, swap_cid) do
    {:create, collection, rkey, record, swap_cid}
  end

  defp build_write(:update, collection, rkey, record, swap_cid) do
    {:update, collection, rkey, record, swap_cid}
  end

  defp build_write(:delete, collection, rkey, _record, swap_cid) do
    {:delete, collection, rkey, swap_cid}
  end

  @spec format_single_write_result(term()) ::
          {:ok, %{uri: term(), cid: term(), validation_status: term()}}
  defp format_single_write_result(result) do
    item =
      case formatted_store_results(result) do
        [first | _rest] -> first
        [] -> result
      end

    {:ok,
     %{
       uri: get_first(item, [:uri, "uri"]),
       cid: get_first(item, [:cid, "cid"]),
       validation_status:
         get_first(item, [
           :validation_status,
           :validationStatus,
           "validationStatus",
           "validation_status"
         ])
     }}
  end

  @spec formatted_store_results(term()) :: [term()]
  defp formatted_store_results(%{results: results}) when is_list(results), do: results
  defp formatted_store_results(%{"results" => results}) when is_list(results), do: results
  defp formatted_store_results(results) when is_list(results), do: results
  defp formatted_store_results(nil), do: []
  defp formatted_store_results(result), do: [result]

  @spec format_apply_results([tuple()], [term()]) :: [map()]
  defp format_apply_results(parsed_writes, results) do
    parsed_writes
    |> Enum.with_index()
    |> Enum.map(fn {write, index} ->
      action = elem(write, 0)
      result = Enum.at(results, index)
      format_apply_result(action, result)
    end)
  end

  @spec format_apply_result(:create | :update | :delete, term()) :: map()
  defp format_apply_result(:delete, _result) do
    %{"$type" => "com.atproto.space.applyWrites#deleteResult"}
  end

  defp format_apply_result(action, result) do
    %{
      "$type" => "com.atproto.space.applyWrites##{action}Result",
      "uri" => get_first(result, [:uri, "uri"]),
      "cid" => get_first(result, [:cid, "cid"]),
      "validationStatus" =>
        get_first(result, [
          :validation_status,
          :validationStatus,
          "validationStatus",
          "validation_status"
        ])
    }
  end

  @spec validate_cid(term()) :: {:ok, %Pesque.CID{}} | error()
  defp validate_cid(cid) when is_binary(cid) and cid != "" do
    case Blob.parse_cid(cid) do
      {:ok, %Pesque.CID{} = parsed} -> {:ok, parsed}
      {:error, _reason} -> {:error, :invalid_cid}
    end
  end

  defp validate_cid(_cid), do: {:error, :invalid_cid}

  @spec ensure_memberspace(map()) :: :ok | error()
  defp ensure_memberspace(policy) do
    if Policy.memberspace?(policy) do
      :ok
    else
      {:error, :not_memberspace}
    end
  end

  @spec validate_member_dids(term()) :: {:ok, [String.t()]} | error()
  defp validate_member_dids(dids) when is_list(dids) do
    if Enum.all?(dids, fn did -> is_binary(did) and Uri.valid_did?(did) end) do
      {:ok, dids}
    else
      {:error, :invalid_members}
    end
  end

  defp validate_member_dids(_dids), do: {:error, :invalid_members}

  @spec format_removed_writers(term()) :: [map()]
  defp format_removed_writers(writers) when is_list(writers) do
    Enum.map(writers, &format_removed_writer/1)
  end

  defp format_removed_writers(_writers), do: []

  @spec format_removed_writer(term()) :: map()
  defp format_removed_writer(writer) do
    base = %{
      "repo" => get_first(writer, [:repo, "repo"]),
      "spaceRev" => get_first(writer, [:space_rev, :spaceRev, "spaceRev", "space_rev"])
    }

    case get_first(writer, [:prev_space_rev, :prevSpaceRev, "prevSpaceRev", "prev_space_rev"]) do
      nil -> base
      prev_space_rev -> Map.put(base, "prevSpaceRev", prev_space_rev)
    end
  end

  @spec format_member(term()) :: map()
  defp format_member(member) do
    %{
      "did" => get_first(member, [:did, "did"]),
      "read" => get_first(member, [:can_read, :read, "can_read", "read"]),
      "write" => get_first(member, [:can_write, :write, "can_write", "write"])
    }
  end

  @spec enqueue_space_update(map(), term()) :: :ok
  defp enqueue_space_update(ref, result) do
    space_rev =
      case result do
        %{space_rev: rev} when is_binary(rev) -> rev
        _other -> nil
      end

    Sync.enqueue_space_update_notifications(ref, space_rev || Store.get_space_rev(ref))
  end

  @spec registered_peer_dids(map()) :: [String.t()]
  defp registered_peer_dids(ref) do
    registration_dids =
      ref
      |> Store.list_registrations()
      |> Enum.map(& &1.syncer_did)

    credential_dids =
      ref
      |> Store.list_sync_credentials()
      |> Enum.map(& &1.peer_did)

    Enum.uniq(registration_dids ++ credential_dids)
  end

  @spec get_first(term(), [term()]) :: term()
  defp get_first(map, keys) when is_map(map) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, value} -> {:found, value}
        :error -> nil
      end
    end)
    |> case do
      {:found, value} -> value
      nil -> nil
    end
  end

  defp get_first(_map, _keys), do: nil
end
