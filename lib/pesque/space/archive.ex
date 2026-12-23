defmodule Pesque.Space.Archive do
  @moduledoc """
  DASL STAR archival for ATProto Spaces.

  Repo archives carry a writer's records, commit, and referenced blobs. Meta
  archives carry a space's policy, members, and writer heads. Imports go
  through `Pesque.Space.Store` only; public repository tables are never touched.
  """

  alias Pesque.{Blob, CID, RepoStore}
  alias Pesque.Accounts.Users
  alias Pesque.Crypto.Star
  alias Pesque.Space
  alias Pesque.Space.{Mac, Policy, Store, Sync, Uri}

  @type actor :: :internal | %{required(:did) => String.t(), optional(atom()) => term()}
  @type params :: map()
  @type error :: {:error, term()}

  @doc """
  Exports one writer's repository inside a space as an `atproto-space-repo`
  STAR archive.
  """
  @spec export_repo_star(actor(), params(), keyword()) ::
          {:ok,
           %{
             star: binary(),
             cid: String.t(),
             rev: String.t(),
             space_rev: String.t() | nil,
             repo: String.t(),
             space: String.t()
           }, map() | nil}
          | error()
  def export_repo_star(actor, params, opts \\ []) do
    with {:ok, space_uri} <- required_space(params),
         {:ok, repo} <- required_repo(params),
         {:ok, ref} <- Uri.parse_space(space_uri),
         :ok <- authorize_repo_read(actor, ref),
         {:ok, writer} <- export_writer(ref, repo) do
      since =
        blank_to_nil(Keyword.get(opts, :since)) ||
          blank_to_nil(param(params, [:since, "since"]))

      {:ok, records} = Store.list_writer_records(ref, repo, since: since)

      blobs =
        if include_blobs?(params, opts) do
          export_blobs(ref, repo)
        else
          []
        end

      meta = %{
        space: Uri.format_space(ref),
        repo: writer.writer_did,
        rev: writer.rev,
        commit_cid: writer.commit_cid,
        space_rev: writer.space_rev
      }

      with {:ok, star} <-
             Star.encode_space_repo(meta, writer_commit(writer), records, blobs),
           {:ok, mac_headers} <- export_mac_headers(ref, writer, opts) do
        {:ok,
         %{
           star: star,
           cid: writer.commit_cid,
           rev: writer.rev,
           space_rev: writer.space_rev,
           repo: writer.writer_did,
           space: Uri.format_space(ref)
         }, mac_headers}
      end
    end
  end

  @doc """
  Imports an `atproto-space-repo` STAR archive for its writer.
  """
  @spec import_repo(actor(), term(), keyword()) ::
          {:ok,
           %{
             space: String.t(),
             repo: String.t(),
             rev: String.t(),
             commit_cid: String.t(),
             imported_records: non_neg_integer(),
             imported_blobs: non_neg_integer()
           }}
          | error()
  def import_repo(actor, archive_binary, opts \\ []) do
    with true <- is_binary(archive_binary),
         {:ok, decoded} <- Star.decode_space_repo(archive_binary),
         :ok <- check_audience(opts, decoded.space),
         {:ok, ref} <- parse_archive_space(decoded.space),
         :ok <- ensure_import_host(actor, ref.space_did),
         :ok <- authorize_import(actor, ref, decoded),
         :ok <- verify_commit(decoded.commit),
         :ok <- import_blobs(decoded.repo, decoded.blobs),
         {:ok, result} <-
           Store.import_writer_records(ref, decoded.repo, decoded.records, rev: decoded.rev) do
      Sync.enqueue_space_update_notifications(ref, result.space_rev,
        repo: decoded.repo,
        rev: result.rev
      )

      {:ok,
       %{
         space: decoded.space,
         repo: decoded.repo,
         rev: result.rev,
         commit_cid: result.commit_cid,
         imported_records: result.imported_records,
         imported_blobs: length(decoded.blobs)
       }}
    else
      false -> {:error, :invalid_archive}
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_archive}
    end
  end

  @doc """
  Exports a space's policy, members, and writer heads as an
  `atproto-space-meta` STAR archive.
  """
  @spec export_space_meta(actor(), params(), keyword()) ::
          {:ok, %{star: binary(), space: String.t(), space_rev: String.t() | nil}} | error()
  def export_space_meta(actor, params, _opts \\ []) do
    with {:ok, space_uri} <- required_space(params),
         {:ok, ref} <- Uri.parse_space(space_uri),
         :ok <- Space.ensure_active_host(ref.space_did),
         :ok <- authorize_owner(actor, ref),
         :ok <- check_meta_read_scope(actor, ref),
         {:ok, space} <- fetch_active_space(ref) do
      members = Store.all_members(ref)
      {:ok, %{writers: writers}} = Store.list_writers(ref, limit: 1000)

      meta = %{space: Uri.format_space(ref), space_rev: space.space_rev}

      case Star.encode_space_meta(meta, space, members, star_writers(writers)) do
        {:ok, star} ->
          {:ok, %{star: star, space: Uri.format_space(ref), space_rev: space.space_rev}}

        {:error, _reason} ->
          {:error, :invalid_archive}
      end
    end
  end

  @doc """
  Imports an `atproto-space-meta` STAR archive.
  """
  @spec import_space_meta(actor(), term(), keyword()) ::
          {:ok,
           %{
             space: String.t(),
             space_rev: String.t() | nil,
             imported_members: non_neg_integer()
           }}
          | error()
  def import_space_meta(actor, archive_binary, opts \\ []) do
    with true <- is_binary(archive_binary),
         {:ok, decoded} <- Star.decode_space_meta(archive_binary),
         :ok <- check_audience(opts, decoded.space),
         {:ok, ref} <- parse_archive_space(decoded.space),
         :ok <- ensure_import_host(actor, ref.space_did),
         :ok <- authorize_owner(actor, ref),
         {:ok, policy} <- Policy.normalize(decoded.space_info.policy),
         {:ok, mode, existing_space} <- meta_mode(ref),
         :ok <- check_meta_manage_scope(actor, ref, mode),
         :ok <- upsert_space(ref, policy, mode, existing_space),
         {:ok, imported_members} <- maybe_import_members(ref, policy, decoded.members) do
      {:ok,
       %{
         space: Uri.format_space(ref),
         space_rev: Store.get_space_rev(ref),
         imported_members: imported_members
       }}
    else
      false -> {:error, :invalid_archive}
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_archive}
    end
  end

  # ---------------------------------------------------------------------------
  # Export helpers
  # ---------------------------------------------------------------------------

  defp authorize_repo_read(:internal, _ref), do: :ok

  defp authorize_repo_read(actor, ref) do
    with :ok <- Space.authorize_read_space(actor, ref) do
      Space.check_read_scope(actor, ref)
    end
  end

  defp export_writer(ref, repo) do
    case Store.get_writer(ref, repo) do
      %{removed_at: nil} = writer -> {:ok, writer}
      %{removed_at: removed_at} when not is_nil(removed_at) -> {:error, :space_record_not_found}
      nil -> {:error, :space_record_not_found}
    end
  end

  defp writer_commit(%{commit_cid: cid, commit_cbor: cbor})
       when is_binary(cid) and is_binary(cbor) do
    %{cid: cid, cbor: cbor}
  end

  defp writer_commit(_writer), do: nil

  defp export_blobs(ref, repo) do
    ref
    |> Store.list_writer_blob_cids(repo)
    |> Enum.flat_map(fn cid_string ->
      with {:ok, cid} <- Blob.parse_cid(cid_string),
           {:ok, bytes, mime_type} <- Blob.fetch(repo, cid),
           true <- is_binary(mime_type) do
        [%{cid: cid_string, bytes: bytes, mime_type: mime_type}]
      else
        _other -> []
      end
    end)
  end

  # STAR encodes plain binaries as CBOR text strings, so a commit CBOR that is
  # not valid UTF-8 cannot be represented by the meta writer entry. The commit
  # CID still identifies it; importSpaceMeta does not consume this field.
  defp star_writers(writers) do
    Enum.map(writers, fn writer ->
      case Map.get(writer, :commit_cbor) do
        cbor when is_binary(cbor) ->
          if String.valid?(cbor), do: writer, else: Map.delete(writer, :commit_cbor)

        _other ->
          writer
      end
    end)
  end

  defp export_mac_headers(ref, writer, opts) do
    case blank_to_nil(Keyword.get(opts, :accept_signature)) do
      nil ->
        {:ok, nil}

      accept_signature ->
        fields = %{
          space: Uri.format_space(ref),
          repo: writer.writer_did,
          rev: writer.rev,
          cid: writer.commit_cid,
          space_rev: writer.space_rev
        }

        with {:ok, parsed} <- Mac.parse_accept_signature(accept_signature),
             {:ok, headers} <- Mac.sign_commit_headers(fields, parsed, opts) do
          {:ok, headers}
        else
          _other -> {:error, :invalid_space_mac}
        end
    end
  end

  defp include_blobs?(params, opts) do
    value =
      case Keyword.fetch(opts, :include_blobs) do
        {:ok, value} ->
          value

        :error ->
          param(params, [:include_blobs, :includeBlobs, "include_blobs", "includeBlobs"], true)
      end

    boolean_param(value, true)
  end

  # ---------------------------------------------------------------------------
  # Import helpers
  # ---------------------------------------------------------------------------

  # Internal imports run while a migrating account is still deactivated, so an
  # existing host is enough; user-facing calls keep the active-host gate.
  defp ensure_import_host(:internal, space_did) do
    case Users.get_user(space_did) do
      nil -> {:error, :space_not_found}
      _user -> :ok
    end
  end

  defp ensure_import_host(_actor, space_did), do: Space.ensure_active_host(space_did)

  defp authorize_import(:internal, _ref, _decoded), do: :ok

  defp authorize_import(actor, ref, decoded) do
    with true <- is_map(actor),
         true <- Map.get(actor, :did) == decoded.repo,
         {:ok, space} <- Store.get_active_space(ref),
         :ok <-
           Policy.authorize_write(
             space.policy,
             ref.space_did,
             decoded.repo,
             member_lookup: &Store.get_member(ref, &1),
             client_id: Map.get(actor, :client_id),
             space_uri: Uri.format_space(ref)
           ),
         :ok <- check_import_scopes(actor, ref, decoded.repo, decoded.records) do
      :ok
    else
      false -> {:error, :forbidden_repo}
      {:error, _reason} = error -> error
    end
  end

  defp check_import_scopes(actor, ref, repo, records) do
    Enum.find_value(records, :ok, fn record ->
      collection = archive_field(record, [:collection, "collection"])
      rkey = archive_field(record, [:rkey, "rkey"])

      if is_binary(collection) and is_binary(rkey) do
        action =
          case Store.get_record(ref, repo, collection, rkey) do
            {:ok, _record} -> :update
            {:error, _reason} -> :create
          end

        case Space.check_write_scope(actor, ref, collection, action) do
          :ok -> nil
          {:error, _reason} = error -> error
        end
      end
    end)
  end

  defp verify_commit(nil), do: :ok
  defp verify_commit(%{cbor: cbor}) when not is_binary(cbor), do: :ok

  defp verify_commit(%{cbor: cbor, cid: cid}) when is_binary(cbor) and is_binary(cid) do
    expected = cbor |> CID.from_data() |> CID.to_string()

    if expected == cid, do: :ok, else: {:error, :invalid_archive}
  end

  defp verify_commit(_commit), do: :ok

  defp import_blobs(_repo, []), do: :ok

  defp import_blobs(repo, blobs) do
    Enum.reduce_while(blobs, :ok, fn blob, :ok ->
      case store_archive_blob(repo, blob) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp store_archive_blob(repo, blob) do
    bytes = Map.get(blob, :bytes)
    cid_string = Map.get(blob, :cid)
    mime_type = Map.get(blob, :mime_type)

    cond do
      not is_binary(bytes) ->
        {:error, :invalid_archive}

      not is_binary(cid_string) ->
        {:error, :invalid_archive}

      not is_binary(mime_type) ->
        {:error, :invalid_archive}

      true ->
        cid = CID.from_data(bytes, CID.raw())

        if CID.to_string(cid) == cid_string do
          case Blob.put(repo, cid, bytes) do
            :ok ->
              _ = RepoStore.put_blob!(repo, cid_string, mime_type, byte_size(bytes))
              :ok

            {:error, _reason} = error ->
              error
          end
        else
          {:error, :invalid_archive}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Meta helpers
  # ---------------------------------------------------------------------------

  defp authorize_owner(:internal, _ref), do: :ok
  defp authorize_owner(actor, ref), do: ensure_authority(actor, ref)

  defp ensure_authority(actor, ref) when is_map(actor) do
    if Map.get(actor, :did) == ref.space_did, do: :ok, else: {:error, :not_authorized}
  end

  defp ensure_authority(_actor, _ref), do: {:error, :not_authorized}

  defp check_meta_read_scope(:internal, _ref), do: :ok

  defp check_meta_read_scope(actor, ref) do
    Space.check_scope(actor,
      space_type: ref.space_type,
      authority: ref.space_did,
      skey: ref.skey,
      action: [:read_self]
    )
  end

  defp fetch_active_space(ref) do
    case Store.get_active_space(ref) do
      {:ok, space} -> {:ok, space}
      {:error, _reason} -> {:error, :space_not_found}
    end
  end

  defp meta_mode(ref) do
    case Store.get_space(ref) do
      {:error, :space_not_found} -> {:ok, :create, nil}
      {:ok, %{deleted_at: nil} = space} -> {:ok, :update, space}
      {:ok, _space} -> {:error, :space_deleted}
    end
  end

  defp check_meta_manage_scope(:internal, _ref, _mode), do: :ok

  defp check_meta_manage_scope(actor, ref, mode) do
    Space.check_scope(actor,
      space_type: ref.space_type,
      authority: ref.space_did,
      skey: ref.skey,
      manage: [mode]
    )
  end

  defp upsert_space(ref, policy, :create, _existing_space) do
    case Store.create_space(ref, policy, policy_publish_writes(ref, nil, policy)) do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp upsert_space(ref, policy, :update, existing_space) do
    old_policy = existing_space.policy

    case Store.update_space(ref, policy,
           publish_writes: policy_publish_writes(ref, old_policy, policy)
         ) do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp policy_publish_writes(ref, old_policy, new_policy) do
    cond do
      Policy.publish_policy?(new_policy) ->
        [{:put, Policy.policy_collection(), "self", Policy.policy_record(new_policy), nil}]

      is_map(old_policy) and Policy.publish_policy?(old_policy) and
          policy_record_exists?(ref) ->
        [{:delete, Policy.policy_collection(), "self", nil}]

      true ->
        []
    end
  end

  defp policy_record_exists?(ref) do
    case Store.get_record(ref, ref.space_did, Policy.policy_collection(), "self") do
      {:ok, _record} -> true
      {:error, _reason} -> false
    end
  end

  defp maybe_import_members(_ref, _policy, []), do: {:ok, 0}

  defp maybe_import_members(ref, policy, members) do
    if Policy.memberspace?(policy) do
      member_input =
        Enum.map(members, fn member ->
          %{
            "did" => Map.fetch!(member, :did),
            "read" => Map.get(member, :can_read, false) == true,
            "write" => Map.get(member, :can_write, false) == true
          }
        end)

      with {:ok, normalized} <- Policy.normalize_members(member_input),
           {:ok, _result} <-
             Store.put_members(ref, normalized, publish_members: Policy.publish_members?(policy)) do
        {:ok, length(normalized)}
      end
    else
      {:ok, 0}
    end
  end

  # ---------------------------------------------------------------------------
  # Shared helpers
  # ---------------------------------------------------------------------------

  defp required_space(params) do
    case blank_to_nil(param(params, [:space, "space"])) do
      value when is_binary(value) -> {:ok, value}
      _other -> {:error, :invalid_request}
    end
  end

  defp required_repo(params) do
    case blank_to_nil(param(params, [:repo, "repo", :writer, "writer"])) do
      value when is_binary(value) ->
        if Uri.valid_did?(value), do: {:ok, value}, else: {:error, :invalid_did}

      _other ->
        {:error, :invalid_request}
    end
  end

  defp parse_archive_space(space) do
    case Uri.parse_space(space) do
      {:ok, ref} -> {:ok, ref}
      {:error, _reason} -> {:error, :invalid_archive}
    end
  end

  defp check_audience(opts, space) do
    case blank_to_nil(Keyword.get(opts, :space)) do
      nil -> :ok
      ^space -> :ok
      _other -> {:error, :bad_space_audience}
    end
  end

  defp archive_field(map, keys) when is_map(map) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, value} -> {:value, value}
        :error -> nil
      end
    end)
    |> case do
      {:value, value} -> value
      nil -> nil
    end
  end

  defp archive_field(_map, _keys), do: nil

  defp param(params, keys, default \\ nil)

  defp param(params, keys, default) when is_map(params) do
    case first_present(params, keys) do
      nil -> default
      value -> value
    end
  end

  defp param(_params, _keys, default), do: default

  defp first_present(params, keys) when is_map(params) and is_list(keys) do
    keys
    |> flatten_keys()
    |> Enum.find_value(fn key ->
      case Map.fetch(params, key) do
        {:ok, nil} -> nil
        {:ok, ""} -> nil
        {:ok, value} -> {:value, value}
        :error -> nil
      end
    end)
    |> case do
      {:value, value} -> value
      nil -> nil
    end
  end

  defp first_present(_params, _keys), do: nil

  defp flatten_keys(keys) when is_list(keys), do: Enum.flat_map(keys, &flatten_keys/1)
  defp flatten_keys(key), do: [key]

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp boolean_param(value, _default) when is_boolean(value), do: value
  defp boolean_param(value, _default) when value in [1, "1", "true"], do: true
  defp boolean_param(value, _default) when value in [0, "0", "false"], do: false
  defp boolean_param(_value, default), do: default
end
