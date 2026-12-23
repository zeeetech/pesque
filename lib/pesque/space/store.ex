defmodule Pesque.Space.Store do
  @moduledoc """
  Persistence and transaction layer for ATProto Spaces (RFC 0016).

  Spaces are identified by their authority DID, space type, and `skey`. Records
  inside a space belong to a writer DID and are persisted together with the
  commit metadata used by space synchronization.
  """

  alias Pesque.{Blob, CBOR, CID, Lexicon, Repo, Tid}
  alias Pesque.Crypto.LtHash
  alias Pesque.Space.{Policy, Uri}

  @write_limit 200
  @default_limit 50
  @max_limit 100
  @default_sync_limit 500
  @max_sync_limit 1_000
  @member_collection "com.atproto.memberspace.member"

  @type space_ref :: %Uri{}

  @type write ::
          {:create, String.t(), String.t() | nil, term(), String.t() | nil}
          | {:update, String.t(), String.t() | nil, term(), String.t() | nil}
          | {:put, String.t(), String.t() | nil, term(), String.t() | nil}
          | {:delete, String.t(), String.t() | nil, String.t() | nil}

  @doc """
  Fetches a space, including deleted spaces.
  """
  @spec get_space(space_ref()) :: {:ok, map()} | {:error, :space_not_found}
  def get_space(%Uri{} = ref) do
    case Repo.query!(
           """
           SELECT space_did, space_type, skey, policy_cbor, allowed_apps,
                  space_rev, deleted_at, created_at, updated_at
           FROM spaces
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
           LIMIT 1
           """,
           space_params(ref)
         ) do
      %{rows: [row]} -> {:ok, space_map_from_row(row)}
      %{rows: []} -> {:error, :space_not_found}
    end
  end

  @doc """
  Fetches a non-deleted space.
  """
  @spec get_active_space(space_ref()) ::
          {:ok, map()} | {:error, :space_not_found | :space_deleted}
  def get_active_space(%Uri{} = ref) do
    case get_space(ref) do
      {:ok, %{deleted_at: nil} = space} -> {:ok, space}
      {:ok, _space} -> {:error, :space_deleted}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Creates a space and optionally publishes its initial records.

  Deleted space URIs are tombstones and cannot be resurrected.
  """
  @spec create_space(space_ref(), map(), [write()]) ::
          {:ok, %{space: String.t(), commit: String.t() | nil}} | {:error, term()}
  def create_space(%Uri{} = ref, policy_map, publish_writes \\ []) do
    Repo.transaction(fn ->
      case Repo.query!(
             """
             SELECT 1 FROM spaces
             WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
             LIMIT 1
             """,
             space_params(ref)
           ) do
        %{rows: [_ | _]} -> Repo.rollback(:space_already_exists)
        %{rows: []} -> :ok
      end

      policy_cbor = CBOR.encode(policy_map)
      allowed_apps = encode_allowed_apps(policy_map)
      now = now_iso()

      Repo.query!(
        """
        INSERT INTO spaces (
          space_did, space_type, skey, policy_cbor, allowed_apps,
          space_rev, deleted_at, created_at, updated_at
        )
        VALUES (?1, ?2, ?3, ?4, ?5, NULL, NULL, ?6, ?7)
        """,
        [
          ref.space_did,
          ref.space_type,
          ref.skey,
          policy_cbor,
          allowed_apps,
          now,
          now
        ]
      )

      commit = publish_write_commit(ref, ref.space_did, publish_writes)

      %{space: Uri.format_space(ref), commit: commit}
    end)
  end

  @doc """
  Updates a space policy and optionally clears members or publishes writes.
  """
  @spec update_space(space_ref(), map(), keyword()) ::
          {:ok,
           %{
             space: String.t(),
             policy: map(),
             commit: String.t() | nil,
             removed_writers: [map()]
           }}
          | {:error, :space_not_found | :space_deleted | term()}
  def update_space(%Uri{} = ref, new_policy_map, opts \\ []) do
    clear_members? = Keyword.get(opts, :clear_members, false) == true
    publish_writes = Keyword.get(opts, :publish_writes, [])

    Repo.transaction(fn ->
      case get_active_space(ref) do
        {:ok, _space} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end

      policy_cbor = CBOR.encode(new_policy_map)
      allowed_apps = encode_allowed_apps(new_policy_map)
      now = now_iso()

      Repo.query!(
        """
        UPDATE spaces
        SET policy_cbor = ?4, allowed_apps = ?5, updated_at = ?6
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        """,
        [
          ref.space_did,
          ref.space_type,
          ref.skey,
          policy_cbor,
          allowed_apps,
          now
        ]
      )

      removed_writers =
        if clear_members? do
          %{rows: member_rows} =
            Repo.query!(
              """
              SELECT member_did
              FROM space_members
              WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
              ORDER BY member_did ASC
              """,
              space_params(ref)
            )

          Repo.query!(
            """
            DELETE FROM space_members
            WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
            """,
            space_params(ref)
          )

          member_rows
          |> Enum.map(fn [member_did] -> member_did end)
          |> remove_writers(ref)
        else
          []
        end

      commit = publish_write_commit(ref, ref.space_did, publish_writes)

      %{
        space: Uri.format_space(ref),
        policy: new_policy_map,
        commit: commit,
        removed_writers: removed_writers
      }
    end)
  end

  @doc """
  Tombstones a space and removes its local contents.

  Records, blobs, and operations are removed only for the authority's own
  repository. Member repositories are left untouched, as required by RFC 0016.
  """
  @spec delete_space(space_ref()) ::
          {:ok, %{space: String.t(), deleted_at: String.t()}}
          | {:error, :space_not_found | :space_deleted}
  def delete_space(%Uri{} = ref) do
    Repo.transaction(fn ->
      case Repo.query!(
             """
             SELECT deleted_at FROM spaces
             WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
             LIMIT 1
             """,
             space_params(ref)
           ) do
        %{rows: []} -> Repo.rollback(:space_not_found)
        %{rows: [[nil]]} -> :ok
        %{rows: [[_deleted_at]]} -> Repo.rollback(:space_deleted)
      end

      now = now_iso()

      Repo.query!(
        """
        UPDATE spaces
        SET deleted_at = ?4, updated_at = ?5
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        """,
        [
          ref.space_did,
          ref.space_type,
          ref.skey,
          now,
          now
        ]
      )

      Repo.query!(
        """
        DELETE FROM space_members
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        """,
        space_params(ref)
      )

      Repo.query!(
        """
        DELETE FROM space_writers
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        """,
        space_params(ref)
      )

      Repo.query!(
        """
        DELETE FROM space_sync_credentials
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        """,
        space_params(ref)
      )

      Repo.query!(
        """
        DELETE FROM space_records
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
        """,
        space_params(ref) ++ [ref.space_did]
      )

      Repo.query!(
        """
        DELETE FROM space_record_blobs
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
        """,
        space_params(ref) ++ [ref.space_did]
      )

      Repo.query!(
        """
        DELETE FROM space_ops
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
        """,
        space_params(ref) ++ [ref.space_did]
      )

      %{space: Uri.format_space(ref), deleted_at: now}
    end)
  end

  @doc """
  Counts every space row that would be removed for an account deletion.
  """
  @spec account_deletion_summary(String.t()) :: map()
  def account_deletion_summary(did) when is_binary(did) do
    %{
      owned_spaces: count_rows!("SELECT COUNT(*) FROM spaces WHERE space_did = ?1", did),
      memberships: count_rows!("SELECT COUNT(*) FROM space_members WHERE member_did = ?1", did),
      writer_entries:
        count_rows!("SELECT COUNT(*) FROM space_writers WHERE writer_did = ?1", did),
      records:
        count_rows!(
          "SELECT COUNT(*) FROM space_records WHERE space_did = ?1 OR writer_did = ?1",
          did
        ),
      blobs:
        count_rows!(
          "SELECT COUNT(*) FROM space_record_blobs WHERE space_did = ?1 OR writer_did = ?1",
          did
        ),
      sync_credentials:
        count_rows!(
          "SELECT COUNT(*) FROM space_sync_credentials WHERE space_did = ?1 OR peer_did = ?1",
          did
        ),
      registrations:
        count_rows!(
          "SELECT COUNT(*) FROM space_sync_registrations WHERE space_did = ?1 OR syncer_did = ?1",
          did
        )
    }
  end

  @doc """
  Deletes every space row involving `did`.

  Call this inside the same `:immediate` transaction as the rest of the account
  purge; it deliberately does not open its own transaction.
  """
  @spec delete_account_space_data!(String.t()) :: :ok
  def delete_account_space_data!(did) when is_binary(did) do
    Repo.query!(
      "DELETE FROM space_record_blobs WHERE space_did = ?1 OR writer_did = ?1",
      [did]
    )

    Repo.query!("DELETE FROM space_ops WHERE space_did = ?1 OR writer_did = ?1", [did])
    Repo.query!("DELETE FROM space_records WHERE space_did = ?1 OR writer_did = ?1", [did])
    Repo.query!("DELETE FROM space_writers WHERE space_did = ?1 OR writer_did = ?1", [did])
    Repo.query!("DELETE FROM space_members WHERE space_did = ?1 OR member_did = ?1", [did])

    Repo.query!(
      "DELETE FROM space_sync_credentials WHERE space_did = ?1 OR peer_did = ?1",
      [did]
    )

    Repo.query!(
      "DELETE FROM space_sync_registrations WHERE space_did = ?1 OR syncer_did = ?1",
      [did]
    )

    Repo.query!("DELETE FROM space_revoked_credentials WHERE space_did = ?1", [did])
    Repo.query!("DELETE FROM spaces WHERE space_did = ?1", [did])

    :ok
  end

  @doc """
  Lists active spaces in deterministic URI order.
  """
  @spec list_spaces(keyword()) ::
          {:ok, %{spaces: [map()], cursor: String.t() | nil}}
  def list_spaces(opts \\ []) do
    authority = blank_to_nil(Keyword.get(opts, :authority))
    space_type = blank_to_nil(Keyword.get(opts, :type))
    cursor = blank_to_nil(Keyword.get(opts, :cursor))
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit), @default_limit, @max_limit)

    %{rows: rows} =
      Repo.query!(
        """
        SELECT space_did, space_type, skey, policy_cbor, allowed_apps,
               space_rev, deleted_at, created_at, updated_at
        FROM spaces
        WHERE deleted_at IS NULL
          AND (?1 IS NULL OR space_did = ?2)
          AND (?3 IS NULL OR space_type = ?4)
          AND (
            ?5 IS NULL OR
            ('at:space/' || space_did || '/' || space_type || '/' || skey) > ?6
          )
        ORDER BY ('at:space/' || space_did || '/' || space_type || '/' || skey) ASC
        LIMIT ?7
        """,
        [
          authority,
          authority,
          space_type,
          space_type,
          cursor,
          cursor,
          limit + 1
        ]
      )

    {page, more?} = split_page(rows, limit)
    spaces = Enum.map(page, &space_map_from_row/1)

    cursor =
      if more? do
        case List.last(spaces) do
          %{space: space} -> space
          _other -> nil
        end
      end

    {:ok, %{spaces: spaces, cursor: cursor}}
  end

  @doc """
  Fetches one member of a space.
  """
  @spec get_member(space_ref(), String.t()) :: map() | nil
  def get_member(%Uri{} = ref, member_did) do
    case Repo.query!(
           """
           SELECT member_did, can_read, can_write, added_at
           FROM space_members
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND member_did = ?4
           LIMIT 1
           """,
           space_params(ref) ++ [member_did]
         ) do
      %{rows: [row]} -> member_map(row)
      %{rows: []} -> nil
    end
  end

  @doc """
  Lists members of a space ordered by DID.
  """
  @spec list_members(space_ref(), keyword()) ::
          {:ok, %{members: [map()], cursor: String.t() | nil}}
  def list_members(%Uri{} = ref, opts \\ []) do
    cursor = blank_to_nil(Keyword.get(opts, :cursor))
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit), @default_limit, @max_limit)

    %{rows: rows} =
      Repo.query!(
        """
        SELECT member_did, can_read, can_write, added_at
        FROM space_members
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
          AND (?4 IS NULL OR member_did > ?5)
        ORDER BY member_did ASC
        LIMIT ?6
        """,
        [ref.space_did, ref.space_type, ref.skey, cursor, cursor, limit + 1]
      )

    {page, more?} = split_page(rows, limit)
    members = Enum.map(page, &member_map/1)

    cursor =
      if more? do
        case List.last(members) do
          %{did: did} -> did
          _other -> nil
        end
      end

    {:ok, %{members: members, cursor: cursor}}
  end

  @doc """
  Returns every member of a space for policy publishing.
  """
  @spec all_members(space_ref()) :: [map()]
  def all_members(%Uri{} = ref) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT member_did, can_read, can_write, added_at
        FROM space_members
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        ORDER BY member_did ASC
        """,
        space_params(ref)
      )

    Enum.map(rows, &member_map/1)
  end

  @doc """
  Upserts space members and removes writer state for members without write access.
  """
  @spec put_members(space_ref(), [map()], keyword()) ::
          {:ok, %{commit: String.t() | nil, removed_writers: [map()]}}
          | {:error, term()}
  def put_members(%Uri{} = ref, members, opts \\ []) do
    publish_members? = Keyword.get(opts, :publish_members, false) == true

    Repo.transaction(fn ->
      now = now_iso()

      Enum.each(members, fn member ->
        Repo.query!(
          """
          INSERT INTO space_members (
            space_did, space_type, skey, member_did, can_read, can_write, added_at
          )
          VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
          ON CONFLICT (space_did, space_type, skey, member_did)
          DO UPDATE SET
            can_read = excluded.can_read,
            can_write = excluded.can_write
          """,
          [
            ref.space_did,
            ref.space_type,
            ref.skey,
            member.did,
            bool_to_int(member.can_read),
            bool_to_int(member.can_write),
            now
          ]
        )
      end)

      removed_writers =
        members
        |> Enum.reject(& &1.can_write)
        |> Enum.map(& &1.did)
        |> remove_writers(ref)

      writes =
        if publish_members? do
          Enum.map(members, fn member ->
            {:put, @member_collection, member.did,
             Policy.member_record(member.can_read, member.can_write), nil}
          end)
        else
          []
        end

      commit = publish_write_commit(ref, ref.space_did, writes)

      %{commit: commit, removed_writers: removed_writers}
    end)
  end

  @doc """
  Removes members from a space and optionally publishes their member records.
  """
  @spec remove_members(space_ref(), [String.t()], keyword()) ::
          {:ok, %{commit: String.t() | nil, removed_writers: [map()]}}
          | {:error, term()}
  def remove_members(%Uri{} = ref, dids, opts \\ []) do
    publish_members? = Keyword.get(opts, :publish_members, false) == true

    Repo.transaction(fn ->
      removed_dids =
        dids
        |> Enum.uniq()
        |> Enum.filter(&member_exists?(ref, &1))

      Enum.each(removed_dids, &delete_member!(ref, &1))
      removed_writers = remove_writers(removed_dids, ref)

      writes =
        if publish_members? and removed_dids != [] do
          Enum.flat_map(removed_dids, fn did ->
            if member_record_exists?(ref, did) do
              [{:delete, @member_collection, did, nil}]
            else
              []
            end
          end)
        else
          []
        end

      commit = publish_write_commit(ref, ref.space_did, writes)

      %{commit: commit, removed_writers: removed_writers}
    end)
  end

  @doc """
  Fetches a space writer.
  """
  @spec get_writer(space_ref(), String.t()) :: map() | nil
  def get_writer(%Uri{} = ref, writer_did) do
    case Repo.query!(
           """
           SELECT writer_did, rev, space_rev, commit_cid, commit_cbor, lthash,
                  removed_at, updated_at
           FROM space_writers
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
           LIMIT 1
           """,
           space_params(ref) ++ [writer_did]
         ) do
      %{rows: [row]} -> writer_map(row)
      %{rows: []} -> nil
    end
  end

  @doc """
  Returns the highest known revision for a space.
  """
  @spec get_space_rev(space_ref()) :: String.t() | nil
  def get_space_rev(%Uri{} = ref), do: do_get_space_rev(ref)

  @doc """
  Marks a writer as removed and advances the space revision.
  """
  @spec remove_writer(space_ref(), String.t()) ::
          {:ok,
           %{repo: String.t(), space_rev: String.t(), prev_space_rev: String.t() | nil} | nil}
  def remove_writer(%Uri{} = ref, writer_did) do
    Repo.transaction(fn -> do_remove_writer(ref, writer_did) end)
  end

  @doc """
  Lists writers for a space, including removed writers.
  """
  @spec list_writers(space_ref(), keyword()) ::
          {:ok, %{writers: [map()], cursor: String.t() | nil}}
  def list_writers(%Uri{} = ref, opts \\ []) do
    cursor = blank_to_nil(Keyword.get(opts, :cursor))
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit), @default_limit, @max_limit)

    %{rows: rows} =
      Repo.query!(
        """
        SELECT writer_did, rev, space_rev, commit_cid, commit_cbor, lthash,
               removed_at, updated_at
        FROM space_writers
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
          AND (?4 IS NULL OR space_rev > ?5)
        ORDER BY space_rev ASC, writer_did ASC
        LIMIT ?6
        """,
        [ref.space_did, ref.space_type, ref.skey, cursor, cursor, limit + 1]
      )

    {page, more?} = split_page(rows, limit)
    writers = Enum.map(page, &writer_map/1)

    cursor =
      if more? do
        case List.last(writers) do
          %{space_rev: space_rev} -> space_rev
          _other -> nil
        end
      end

    {:ok, %{writers: writers, cursor: cursor}}
  end

  @doc """
  Builds a space commit from a writer revision and LtHash state.
  """
  @spec build_commit(String.t(), String.t(), String.t(), term()) :: %{
          commit: map(),
          commit_cbor: binary(),
          commit_cid: String.t(),
          data: binary()
        }
  def build_commit(writer_did, space_uri, rev, lthash_state) do
    data = LtHash.digest(lthash_state)

    commit = %{
      "ver" => 1,
      "repo" => writer_did,
      "space" => space_uri,
      "rev" => rev,
      "data" => %CBOR.Bytes{data: data}
    }

    commit_cbor = CBOR.encode(commit)
    commit_cid = commit_cbor |> CID.from_data() |> CID.to_string()

    %{
      commit: commit,
      commit_cbor: commit_cbor,
      commit_cid: commit_cid,
      data: data
    }
  end

  @doc """
  Applies up to 200 space record writes atomically.
  """
  @spec apply_writes(space_ref(), String.t(), [write()], keyword()) ::
          {:ok, map() | nil} | {:error, term()}
  def apply_writes(%Uri{} = ref, writer_did, writes, _opts \\ []) do
    cond do
      length(writes) > @write_limit ->
        {:error, :too_many_writes}

      writes == [] ->
        {:ok, nil}

      true ->
        Repo.transaction(fn -> do_apply_writes(ref, writer_did, writes) end)
    end
  end

  @doc """
  Deletes a writer's records except those in the given collections.
  """
  @spec clear_records(space_ref(), String.t(), [String.t()]) ::
          {:ok, map() | nil}
  def clear_records(%Uri{} = ref, writer_did, keep_collections \\ []) do
    Repo.transaction(fn ->
      {prev_rev, _lthash} = current_writer_state(ref, writer_did)
      now = now_iso()

      %{rows: rows} =
        Repo.query!(
          """
          SELECT collection, rkey, cid
          FROM space_records
          WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
          ORDER BY collection ASC, rkey ASC
          """,
          space_params(ref) ++ [writer_did]
        )

      {to_keep, to_delete} =
        Enum.split_with(rows, fn [collection, _rkey, _cid] ->
          collection in keep_collections
        end)

      if to_delete == [] do
        nil
      else
        rev = Tid.next_str(prev_rev)

        to_delete
        |> Enum.with_index()
        |> Enum.each(fn {[collection, rkey, _cid], idx} ->
          delete_record!(ref, writer_did, collection, rkey)

          insert_op!(
            ref,
            writer_did,
            rev,
            idx,
            "delete",
            collection,
            rkey,
            nil,
            nil,
            now
          )
        end)

        lthash =
          Enum.reduce(to_keep, LtHash.empty(), fn [collection, rkey, cid], state ->
            LtHash.add_record(state, collection, rkey, cid)
          end)

        commit =
          build_commit(writer_did, Uri.format_space(ref), rev, lthash)

        space_rev = Tid.next_str(do_get_space_rev(ref))

        upsert_writer!(
          ref,
          writer_did,
          rev,
          space_rev,
          commit.commit_cid,
          commit.commit_cbor,
          lthash,
          now
        )

        touch_space!(ref, space_rev, now)

        %{
          rev: rev,
          space_rev: space_rev,
          commit_cid: commit.commit_cid,
          data: commit.data,
          deleted_count: length(to_delete)
        }
      end
    end)
  end

  @doc """
  Fetches one record from a writer's repository in a space.
  """
  @spec get_record(space_ref(), String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, %{uri: String.t(), cid: String.t(), value: map(), rev: String.t()}}
          | {:error, :space_record_not_found}
  def get_record(%Uri{} = ref, writer_did, collection, rkey, expected_cid \\ nil) do
    case Repo.query!(
           """
           SELECT cid, value_cbor, rev
           FROM space_records
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
             AND writer_did = ?4 AND collection = ?5 AND rkey = ?6
           LIMIT 1
           """,
           [ref.space_did, ref.space_type, ref.skey, writer_did, collection, rkey]
         ) do
      %{rows: [[cid, value_cbor, rev]]} ->
        if is_binary(expected_cid) and cid != expected_cid do
          {:error, :space_record_not_found}
        else
          {:ok,
           %{
             uri:
               Uri.format_record(
                 ref.space_did,
                 ref.space_type,
                 ref.skey,
                 writer_did,
                 collection,
                 rkey
               ),
             cid: cid,
             value: decode_record(value_cbor),
             rev: rev
           }}
        end

      %{rows: []} ->
        {:error, :space_record_not_found}
    end
  end

  @doc """
  Lists a writer's records in one collection.
  """
  @spec list_records(space_ref(), String.t(), String.t(), keyword()) ::
          {:ok, %{records: [map()], cursor: String.t() | nil}}
  def list_records(%Uri{} = ref, writer_did, collection, opts \\ []) do
    limit = clamp_limit(Keyword.get(opts, :limit, @default_limit), @default_limit, @max_limit)
    reverse? = Keyword.get(opts, :reverse, false) == true
    exclude_values? = Keyword.get(opts, :exclude_values, false) == true
    cursor = record_cursor_rkey(Keyword.get(opts, :cursor))
    order = if reverse?, do: "DESC", else: "ASC"
    comparison = if reverse?, do: "<", else: ">"

    %{rows: rows} =
      Repo.query!(
        """
        SELECT rkey, cid, value_cbor
        FROM space_records
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
          AND collection = ?5
          AND (?6 IS NULL OR rkey #{comparison} ?7)
        ORDER BY rkey #{order}
        LIMIT ?8
        """,
        [
          ref.space_did,
          ref.space_type,
          ref.skey,
          writer_did,
          collection,
          cursor,
          cursor,
          limit + 1
        ]
      )

    {page, more?} = split_page(rows, limit)

    records =
      Enum.map(page, fn [rkey, cid, value_cbor] ->
        record = %{
          "uri" =>
            Uri.format_record(
              ref.space_did,
              ref.space_type,
              ref.skey,
              writer_did,
              collection,
              rkey
            ),
          "cid" => cid
        }

        if exclude_values? do
          record
        else
          Map.put(record, "value", decode_record(value_cbor))
        end
      end)

    cursor =
      if more? do
        case List.last(page) do
          [rkey, _cid, _value_cbor] -> rkey
          _other -> nil
        end
      end

    {:ok, %{records: records, cursor: cursor}}
  end

  @doc """
  Checks whether a blob CID is referenced by a writer in a space.
  """
  @spec blob_in_space?(space_ref(), String.t(), String.t()) :: boolean()
  def blob_in_space?(%Uri{} = ref, writer_did, cid) do
    case Repo.query!(
           """
           SELECT 1
           FROM space_record_blobs
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
             AND writer_did = ?4 AND cid = ?5
           LIMIT 1
           """,
           [ref.space_did, ref.space_type, ref.skey, writer_did, cid]
         ) do
      %{rows: [_ | _]} -> true
      %{rows: []} -> false
    end
  end

  @doc """
  Lists distinct blob CIDs referenced by a writer in a space.
  """
  @spec list_blobs(space_ref(), String.t(), keyword()) ::
          {:ok, %{cids: [String.t()], cursor: String.t() | nil}}
  def list_blobs(%Uri{} = ref, writer_did, opts \\ []) do
    cursor = blank_to_nil(Keyword.get(opts, :cursor))

    limit =
      clamp_limit(
        Keyword.get(opts, :limit, @default_sync_limit),
        @default_sync_limit,
        @max_sync_limit
      )

    %{rows: rows} =
      Repo.query!(
        """
        SELECT DISTINCT cid
        FROM space_record_blobs
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
          AND (?5 IS NULL OR cid > ?6)
        ORDER BY cid ASC
        LIMIT ?7
        """,
        [
          ref.space_did,
          ref.space_type,
          ref.skey,
          writer_did,
          cursor,
          cursor,
          limit + 1
        ]
      )

    {page, more?} = split_page(rows, limit)
    cids = Enum.map(page, fn [cid] -> cid end)

    cursor =
      if more? do
        List.last(cids)
      end

    {:ok, %{cids: cids, cursor: cursor}}
  end

  @doc """
  Lists a writer's operation log in revision order.
  """
  @spec list_ops(space_ref(), String.t(), keyword()) ::
          {:ok, %{ops: [map()], cursor: String.t() | nil}}
  def list_ops(%Uri{} = ref, writer_did, opts \\ []) do
    since = blank_to_nil(Keyword.get(opts, :since))
    cursor = parse_seq_cursor(Keyword.get(opts, :cursor))

    limit =
      clamp_limit(
        Keyword.get(opts, :limit, @default_sync_limit),
        @default_sync_limit,
        @max_sync_limit
      )

    %{rows: rows} =
      Repo.query!(
        """
        SELECT seq, space_did, space_type, skey, writer_did, rev, idx, action,
               collection, rkey, cid, record_cbor, created_at
        FROM space_ops
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
          AND (?5 IS NULL OR rev > ?6)
          AND (?7 IS NULL OR seq > ?8)
        ORDER BY rev ASC, idx ASC, seq ASC
        LIMIT ?9
        """,
        [
          ref.space_did,
          ref.space_type,
          ref.skey,
          writer_did,
          since,
          since,
          cursor,
          cursor,
          limit + 1
        ]
      )

    {page, more?} = split_page(rows, limit)
    ops = Enum.map(page, &op_map/1)

    cursor =
      if more? do
        case List.last(ops) do
          %{seq: seq} -> Integer.to_string(seq)
          _other -> nil
        end
      end

    {:ok, %{ops: ops, cursor: cursor}}
  end

  @doc """
  Lists a writer's current records ordered by collection and record key.

  Pass `:since` to return only records whose revision is greater than the
  given revision.
  """
  @spec list_writer_records(space_ref(), String.t(), keyword()) ::
          {:ok, [map()]}
  def list_writer_records(%Uri{} = ref, writer_did, opts \\ [])
      when is_binary(writer_did) do
    since = blank_to_nil(Keyword.get(opts, :since))

    {where_since, params} =
      if is_binary(since) do
        {" AND rev > ?5", space_params(ref) ++ [writer_did, since]}
      else
        {"", space_params(ref) ++ [writer_did]}
      end

    %{rows: rows} =
      Repo.query!(
        """
        SELECT collection, rkey, cid, value_cbor, rev
        FROM space_records
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4#{where_since}
        ORDER BY collection ASC, rkey ASC
        """,
        params
      )

    {:ok,
     Enum.map(rows, fn [collection, rkey, cid, value_cbor, rev] ->
       %{
         collection: collection,
         rkey: rkey,
         cid: cid,
         value_cbor: value_cbor,
         rev: rev
       }
     end)}
  end

  @doc """
  Imports a set of records for one writer from a STAR archive.

  The caller supplies DAG-CBOR record bytes, so this path never goes through
  the public `records`/`record_blobs` tables. Policy collections are refused
  unless the caller explicitly opts in.
  """
  @spec import_writer_records(space_ref(), String.t(), [map()], keyword()) ::
          {:ok,
           %{
             rev: String.t(),
             space_rev: String.t(),
             commit_cid: String.t(),
             imported_records: non_neg_integer()
           }}
          | {:error, term()}
  def import_writer_records(%Uri{} = ref, writer_did, records, opts \\ [])
      when is_binary(writer_did) and is_list(records) do
    allow_policy_collections? = Keyword.get(opts, :allow_policy_collections, false) == true

    Repo.transaction(fn ->
      {prev_rev, lthash} = current_writer_state(ref, writer_did)
      rev = import_rev(prev_rev, Keyword.get(opts, :rev))
      now = now_iso()

      lthash =
        records
        |> Enum.with_index()
        |> Enum.reduce(lthash, fn {record, idx}, lthash ->
          import_record(
            ref,
            writer_did,
            record,
            idx,
            rev,
            lthash,
            now,
            allow_policy_collections?
          )
        end)

      commit = build_commit(writer_did, Uri.format_space(ref), rev, lthash)
      space_rev = Tid.next_str(do_get_space_rev(ref))

      upsert_writer!(
        ref,
        writer_did,
        rev,
        space_rev,
        commit.commit_cid,
        commit.commit_cbor,
        lthash,
        now
      )

      touch_space!(ref, space_rev, now)

      %{
        rev: rev,
        space_rev: space_rev,
        commit_cid: commit.commit_cid,
        imported_records: length(records)
      }
    end)
  end

  @doc """
  Lists the distinct blob CIDs referenced by one writer in a space.
  """
  @spec list_writer_blob_cids(space_ref(), String.t()) :: [String.t()]
  def list_writer_blob_cids(%Uri{} = ref, writer_did) when is_binary(writer_did) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT DISTINCT cid
        FROM space_record_blobs
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
        ORDER BY cid ASC
        """,
        space_params(ref) ++ [writer_did]
      )

    Enum.map(rows, fn [cid] -> cid end)
  end

  defp do_apply_writes(ref, writer_did, writes) do
    if length(writes) > @write_limit do
      Repo.rollback(:too_many_writes)
    end

    {prev_rev, lthash} = current_writer_state(ref, writer_did)
    rev = Tid.next_str(prev_rev)

    {lthash, results} =
      writes
      |> Enum.with_index()
      |> Enum.reduce({lthash, []}, fn {write, idx}, {state, results} ->
        {next_state, result} = apply_write(ref, writer_did, write, idx, rev, state)
        {next_state, [result | results]}
      end)

    commit = build_commit(writer_did, Uri.format_space(ref), rev, lthash)
    space_rev = Tid.next_str(do_get_space_rev(ref))
    now = now_iso()

    upsert_writer!(
      ref,
      writer_did,
      rev,
      space_rev,
      commit.commit_cid,
      commit.commit_cbor,
      lthash,
      now
    )

    touch_space!(ref, space_rev, now)

    %{
      rev: rev,
      space_rev: space_rev,
      commit_cid: commit.commit_cid,
      data: commit.data,
      results: Enum.reverse(results)
    }
  end

  defp apply_write(
         ref,
         writer_did,
         {:create, collection, rkey, record_json, swap_cid},
         idx,
         rev,
         lthash
       ) do
    rkey = rkey || Tid.next_str()
    existing_cid = existing_cid(ref, writer_did, collection, rkey)
    validate_swap!(swap_cid, existing_cid)

    if existing_cid != nil do
      Repo.rollback(:space_record_already_exists)
    end

    write_record(
      ref,
      writer_did,
      collection,
      rkey,
      record_json,
      existing_cid,
      idx,
      rev,
      lthash,
      "create"
    )
  end

  defp apply_write(
         ref,
         writer_did,
         {:update, collection, rkey, record_json, swap_cid},
         idx,
         rev,
         lthash
       ) do
    rkey = rkey || Tid.next_str()
    existing_cid = existing_cid(ref, writer_did, collection, rkey)
    validate_swap!(swap_cid, existing_cid)

    if existing_cid == nil do
      Repo.rollback(:space_record_not_found)
    end

    write_record(
      ref,
      writer_did,
      collection,
      rkey,
      record_json,
      existing_cid,
      idx,
      rev,
      lthash,
      "update"
    )
  end

  defp apply_write(
         ref,
         writer_did,
         {:put, collection, rkey, record_json, swap_cid},
         idx,
         rev,
         lthash
       ) do
    rkey = rkey || Tid.next_str()
    existing_cid = existing_cid(ref, writer_did, collection, rkey)
    validate_swap!(swap_cid, existing_cid)
    action = if existing_cid == nil, do: "create", else: "update"

    write_record(
      ref,
      writer_did,
      collection,
      rkey,
      record_json,
      existing_cid,
      idx,
      rev,
      lthash,
      action
    )
  end

  defp apply_write(
         ref,
         writer_did,
         {:delete, collection, rkey, swap_cid},
         idx,
         rev,
         lthash
       ) do
    rkey = rkey || Tid.next_str()
    existing_cid = existing_cid(ref, writer_did, collection, rkey)
    validate_swap!(swap_cid, existing_cid)

    if existing_cid == nil do
      Repo.rollback(:space_record_not_found)
    end

    lthash = LtHash.remove_record(lthash, collection, rkey, existing_cid)
    delete_record!(ref, writer_did, collection, rkey)
    now = now_iso()

    insert_op!(
      ref,
      writer_did,
      rev,
      idx,
      "delete",
      collection,
      rkey,
      nil,
      nil,
      now
    )

    {lthash, %{action: :delete}}
  end

  defp write_record(
         ref,
         writer_did,
         collection,
         rkey,
         record_json,
         existing_cid,
         idx,
         rev,
         lthash,
         action
       ) do
    lex_record =
      case Lexicon.from_json(record_json) do
        {:ok, record} -> record
        {:error, _reason} -> Repo.rollback(:invalid_record)
      end

    value_cbor = CBOR.encode(lex_record)
    new_cid = value_cbor |> CID.from_data() |> CID.to_string()
    blob_cids = value_cbor |> Blob.refs_in_record() |> Enum.uniq()

    lthash =
      if existing_cid == nil do
        lthash
      else
        LtHash.remove_record(lthash, collection, rkey, existing_cid)
      end

    lthash = LtHash.add_record(lthash, collection, rkey, new_cid)
    now = now_iso()

    Repo.query!(
      """
      INSERT INTO space_records (
        space_did, space_type, skey, writer_did, collection, rkey,
        cid, value_cbor, rev, created_at
      )
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
      ON CONFLICT (space_did, space_type, skey, writer_did, collection, rkey)
      DO UPDATE SET
        cid = excluded.cid,
        value_cbor = excluded.value_cbor,
        rev = excluded.rev,
        created_at = excluded.created_at
      """,
      [
        ref.space_did,
        ref.space_type,
        ref.skey,
        writer_did,
        collection,
        rkey,
        new_cid,
        value_cbor,
        rev,
        now
      ]
    )

    Repo.query!(
      """
      DELETE FROM space_record_blobs
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        AND writer_did = ?4 AND collection = ?5 AND rkey = ?6
      """,
      [ref.space_did, ref.space_type, ref.skey, writer_did, collection, rkey]
    )

    Enum.each(blob_cids, fn cid ->
      Repo.query!(
        """
        INSERT INTO space_record_blobs (
          space_did, space_type, skey, writer_did, collection, rkey, cid
        )
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
        """,
        [ref.space_did, ref.space_type, ref.skey, writer_did, collection, rkey, cid]
      )
    end)

    insert_op!(
      ref,
      writer_did,
      rev,
      idx,
      action,
      collection,
      rkey,
      new_cid,
      value_cbor,
      now
    )

    result = %{
      action: String.to_atom(action),
      uri:
        Uri.format_record(
          ref.space_did,
          ref.space_type,
          ref.skey,
          writer_did,
          collection,
          rkey
        ),
      cid: new_cid,
      validation_status: "unknown"
    }

    {lthash, result}
  end

  defp insert_op!(
         ref,
         writer_did,
         rev,
         idx,
         action,
         collection,
         rkey,
         cid,
         record_cbor,
         now
       ) do
    Repo.query!(
      """
      INSERT INTO space_ops (
        space_did, space_type, skey, writer_did, rev, idx, action,
        collection, rkey, cid, record_cbor, created_at
      )
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
      """,
      [
        ref.space_did,
        ref.space_type,
        ref.skey,
        writer_did,
        rev,
        idx,
        action,
        collection,
        rkey,
        cid,
        record_cbor,
        now
      ]
    )
  end

  defp delete_record!(ref, writer_did, collection, rkey) do
    Repo.query!(
      """
      DELETE FROM space_records
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        AND writer_did = ?4 AND collection = ?5 AND rkey = ?6
      """,
      [ref.space_did, ref.space_type, ref.skey, writer_did, collection, rkey]
    )

    Repo.query!(
      """
      DELETE FROM space_record_blobs
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        AND writer_did = ?4 AND collection = ?5 AND rkey = ?6
      """,
      [ref.space_did, ref.space_type, ref.skey, writer_did, collection, rkey]
    )
  end

  defp existing_cid(ref, writer_did, collection, rkey) do
    case Repo.query!(
           """
           SELECT cid FROM space_records
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
             AND writer_did = ?4 AND collection = ?5 AND rkey = ?6
           LIMIT 1
           """,
           [ref.space_did, ref.space_type, ref.skey, writer_did, collection, rkey]
         ) do
      %{rows: [[cid]]} -> cid
      %{rows: []} -> nil
    end
  end

  defp validate_swap!(nil, _existing_cid), do: :ok

  defp validate_swap!(swap_cid, existing_cid) when swap_cid == existing_cid,
    do: :ok

  defp validate_swap!(_swap_cid, _existing_cid),
    do: Repo.rollback(:bad_record_swap)

  defp import_record(
         ref,
         writer_did,
         record,
         idx,
         rev,
         lthash,
         now,
         allow_policy_collections?
       ) do
    collection = import_field(record, [:collection, "collection"])
    rkey = import_field(record, [:rkey, "rkey"])
    value_cbor = import_field(record, [:value_cbor, "value_cbor", :cbor, "cbor"])
    supplied_cid = import_field(record, [:cid, "cid"])

    unless is_binary(collection) and is_binary(rkey) and is_binary(value_cbor) do
      Repo.rollback(:invalid_archive)
    end

    if not allow_policy_collections? and Policy.policy_collection?(collection) do
      Repo.rollback(:policy_record_forbidden)
    end

    cid = value_cbor |> CID.from_data() |> CID.to_string()

    if is_binary(supplied_cid) and supplied_cid != cid do
      Repo.rollback(:invalid_archive)
    end

    existing_cid = existing_cid(ref, writer_did, collection, rkey)

    lthash =
      if existing_cid == nil do
        lthash
      else
        LtHash.remove_record(lthash, collection, rkey, existing_cid)
      end

    lthash = LtHash.add_record(lthash, collection, rkey, cid)
    blob_cids = value_cbor |> Blob.refs_in_record() |> Enum.uniq()
    action = if existing_cid == nil, do: "create", else: "update"

    Repo.query!(
      """
      INSERT INTO space_records (
        space_did, space_type, skey, writer_did, collection, rkey,
        cid, value_cbor, rev, created_at
      )
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
      ON CONFLICT (space_did, space_type, skey, writer_did, collection, rkey)
      DO UPDATE SET
        cid = excluded.cid,
        value_cbor = excluded.value_cbor,
        rev = excluded.rev,
        created_at = excluded.created_at
      """,
      [
        ref.space_did,
        ref.space_type,
        ref.skey,
        writer_did,
        collection,
        rkey,
        cid,
        value_cbor,
        rev,
        now
      ]
    )

    Repo.query!(
      """
      DELETE FROM space_record_blobs
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        AND writer_did = ?4 AND collection = ?5 AND rkey = ?6
      """,
      [ref.space_did, ref.space_type, ref.skey, writer_did, collection, rkey]
    )

    Enum.each(blob_cids, fn blob_cid ->
      Repo.query!(
        """
        INSERT INTO space_record_blobs (
          space_did, space_type, skey, writer_did, collection, rkey, cid
        )
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
        """,
        [ref.space_did, ref.space_type, ref.skey, writer_did, collection, rkey, blob_cid]
      )
    end)

    insert_op!(
      ref,
      writer_did,
      rev,
      idx,
      action,
      collection,
      rkey,
      cid,
      value_cbor,
      now
    )

    lthash
  end

  defp import_field(record, keys) when is_map(record) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(record, key) do
        {:ok, value} -> {:value, value}
        :error -> nil
      end
    end)
    |> case do
      {:value, value} -> value
      nil -> nil
    end
  end

  defp import_field(_record, _keys), do: nil

  defp import_rev(prev_rev, requested) when is_binary(requested) do
    with true <- Tid.valid?(requested),
         {:ok, requested_value} <- Tid.decode(requested) do
      case prev_rev do
        nil ->
          requested

        prev when is_binary(prev) ->
          case Tid.decode(prev) do
            {:ok, prev_value} when requested_value > prev_value -> requested
            _other -> Tid.next_str(prev_rev)
          end

        _other ->
          requested
      end
    else
      _other -> Tid.next_str(prev_rev)
    end
  end

  defp import_rev(prev_rev, _requested), do: Tid.next_str(prev_rev)

  defp current_writer_state(ref, writer_did) do
    case Repo.query!(
           """
           SELECT rev, lthash FROM space_writers
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
           LIMIT 1
           """,
           space_params(ref) ++ [writer_did]
         ) do
      %{rows: [[rev, lthash]]} ->
        {rev, lthash || LtHash.empty()}

      %{rows: []} ->
        {nil, LtHash.empty()}
    end
  end

  defp upsert_writer!(
         ref,
         writer_did,
         rev,
         space_rev,
         commit_cid,
         commit_cbor,
         lthash,
         now
       ) do
    Repo.query!(
      """
      INSERT INTO space_writers (
        space_did, space_type, skey, writer_did, rev, space_rev,
        commit_cid, commit_cbor, lthash, removed_at, updated_at
      )
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, NULL, ?10)
      ON CONFLICT (space_did, space_type, skey, writer_did)
      DO UPDATE SET
        rev = excluded.rev,
        space_rev = excluded.space_rev,
        commit_cid = excluded.commit_cid,
        commit_cbor = excluded.commit_cbor,
        lthash = excluded.lthash,
        removed_at = NULL,
        updated_at = excluded.updated_at
      """,
      [
        ref.space_did,
        ref.space_type,
        ref.skey,
        writer_did,
        rev,
        space_rev,
        commit_cid,
        commit_cbor,
        lthash,
        now
      ]
    )
  end

  defp touch_space!(ref, space_rev, now) do
    Repo.query!(
      """
      UPDATE spaces
      SET space_rev = ?4, updated_at = ?5
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
      """,
      [ref.space_did, ref.space_type, ref.skey, space_rev, now]
    )
  end

  defp do_get_space_rev(ref) do
    %{rows: [[space_rev]]} =
      Repo.query!(
        """
        SELECT MAX(space_rev)
        FROM (
          SELECT space_rev FROM space_writers
          WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
            AND space_rev IS NOT NULL
          UNION ALL
          SELECT space_rev FROM spaces
          WHERE space_did = ?4 AND space_type = ?5 AND skey = ?6
            AND space_rev IS NOT NULL
        ) AS revisions
        """,
        [
          ref.space_did,
          ref.space_type,
          ref.skey,
          ref.space_did,
          ref.space_type,
          ref.skey
        ]
      )

    space_rev
  end

  defp do_remove_writer(ref, writer_did) do
    case Repo.query!(
           """
           SELECT removed_at FROM space_writers
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
           LIMIT 1
           """,
           space_params(ref) ++ [writer_did]
         ) do
      %{rows: []} ->
        nil

      %{rows: [[removed_at]]} when not is_nil(removed_at) ->
        nil

      %{rows: [[nil]]} ->
        prev_space_rev = do_get_space_rev(ref)
        space_rev = Tid.next_str(prev_space_rev)
        now = now_iso()

        Repo.query!(
          """
          UPDATE space_writers
          SET removed_at = ?5, space_rev = ?6, updated_at = ?7
          WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND writer_did = ?4
          """,
          [
            ref.space_did,
            ref.space_type,
            ref.skey,
            writer_did,
            now,
            space_rev,
            now
          ]
        )

        touch_space!(ref, space_rev, now)

        %{repo: writer_did, space_rev: space_rev, prev_space_rev: prev_space_rev}
    end
  end

  defp remove_writers(dids, ref) do
    dids
    |> Enum.reduce([], fn did, removed ->
      case do_remove_writer(ref, did) do
        nil -> removed
        result -> [result | removed]
      end
    end)
    |> Enum.reverse()
  end

  defp publish_write_commit(_ref, _writer_did, []), do: nil

  defp publish_write_commit(ref, writer_did, writes) do
    %{commit_cid: commit_cid} = do_apply_writes(ref, writer_did, writes)
    commit_cid
  end

  defp member_exists?(ref, did) do
    case Repo.query!(
           """
           SELECT 1 FROM space_members
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND member_did = ?4
           LIMIT 1
           """,
           space_params(ref) ++ [did]
         ) do
      %{rows: [_ | _]} -> true
      %{rows: []} -> false
    end
  end

  defp delete_member!(ref, did) do
    Repo.query!(
      """
      DELETE FROM space_members
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND member_did = ?4
      """,
      space_params(ref) ++ [did]
    )
  end

  defp member_record_exists?(ref, did) do
    case Repo.query!(
           """
           SELECT 1 FROM space_records
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
             AND writer_did = ?4 AND collection = ?5 AND rkey = ?6
           LIMIT 1
           """,
           [
             ref.space_did,
             ref.space_type,
             ref.skey,
             ref.space_did,
             @member_collection,
             did
           ]
         ) do
      %{rows: [_ | _]} -> true
      %{rows: []} -> false
    end
  end

  defp encode_allowed_apps(policy_map) do
    case Policy.allowed_apps(policy_map) do
      nil -> nil
      allowed_apps -> JSON.encode!(allowed_apps)
    end
  end

  defp decode_record(value_cbor) do
    value_cbor
    |> CBOR.decode!()
    |> Lexicon.to_json()
  end

  defp space_params(ref), do: [ref.space_did, ref.space_type, ref.skey]

  defp count_rows!(sql, did) do
    %{rows: [[count]]} = Repo.query!(sql, [did])
    count
  end

  defp space_map_from_row([
         space_did,
         space_type,
         skey,
         policy_cbor,
         allowed_apps,
         space_rev,
         deleted_at,
         created_at,
         updated_at
       ]) do
    %{
      space_did: space_did,
      space_type: space_type,
      skey: skey,
      space: Uri.format_space(space_did, space_type, skey),
      policy: CBOR.decode!(policy_cbor),
      allowed_apps: decode_allowed_apps(allowed_apps),
      space_rev: space_rev,
      deleted_at: deleted_at,
      created_at: created_at,
      updated_at: updated_at
    }
  end

  defp decode_allowed_apps(nil), do: nil
  defp decode_allowed_apps(json), do: JSON.decode!(json)

  defp member_map([member_did, can_read, can_write, added_at]) do
    %{
      did: member_did,
      can_read: to_boolean(can_read),
      can_write: to_boolean(can_write),
      added_at: added_at
    }
  end

  defp writer_map([
         writer_did,
         rev,
         space_rev,
         commit_cid,
         commit_cbor,
         lthash,
         removed_at,
         updated_at
       ]) do
    %{
      writer_did: writer_did,
      rev: rev,
      space_rev: space_rev,
      commit_cid: commit_cid,
      commit_cbor: commit_cbor,
      lthash: lthash,
      removed_at: removed_at,
      updated_at: updated_at
    }
  end

  defp op_map([
         seq,
         space_did,
         space_type,
         skey,
         writer_did,
         rev,
         idx,
         action,
         collection,
         rkey,
         cid,
         record_cbor,
         created_at
       ]) do
    %{
      seq: seq,
      space_did: space_did,
      space_type: space_type,
      skey: skey,
      writer_did: writer_did,
      rev: rev,
      idx: idx,
      action: action,
      collection: collection,
      rkey: rkey,
      cid: cid,
      record_cbor: record_cbor,
      created_at: created_at
    }
  end

  defp split_page(rows, limit) do
    if length(rows) > limit do
      {Enum.take(rows, limit), true}
    else
      {rows, false}
    end
  end

  defp clamp_limit(value, _default, max) when is_integer(value) do
    value |> max(1) |> min(max)
  end

  defp clamp_limit(_value, default, _max), do: default

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) != "" do
      value
    end
  end

  defp blank_to_nil(_value), do: nil

  defp record_cursor_rkey(nil), do: nil

  defp record_cursor_rkey(cursor) when is_binary(cursor) do
    cursor = String.trim(cursor)

    cond do
      cursor == "" ->
        nil

      String.starts_with?(cursor, "at:space/") ->
        parsed = Uri.parse_record(cursor)

        rkey =
          case parsed do
            {:ok, ref} when is_map(ref) -> Map.get(ref, :rkey)
            _other -> nil
          end

        if is_binary(rkey) do
          rkey
        else
          cursor |> String.split("/") |> List.last()
        end

      true ->
        cursor
    end
  end

  defp record_cursor_rkey(_cursor), do: nil

  defp parse_seq_cursor(nil), do: nil
  defp parse_seq_cursor(cursor) when is_integer(cursor), do: cursor

  defp parse_seq_cursor(cursor) when is_binary(cursor) do
    case Integer.parse(cursor) do
      {seq, _rest} -> seq
      :error -> nil
    end
  end

  defp parse_seq_cursor(_cursor), do: nil

  defp to_boolean(value) when value in [1, true], do: true
  defp to_boolean(_value), do: false

  defp bool_to_int(true), do: 1
  defp bool_to_int(1), do: 1
  defp bool_to_int(_value), do: 0

  defp now_iso do
    DateTime.utc_now()
    |> DateTime.to_iso8601()
  end

  # ---------------------------------------------------------------------------
  # Federated Sync: Credentials, Registrations, Remote Writers & Notifications
  # ---------------------------------------------------------------------------

  @doc """
  Stores a sync credential (inbound or outbound) with its HPKE encapsulated key
  and derived 32-byte MAC key.
  """
  @spec put_sync_credential(map()) :: {:ok, map()}
  def put_sync_credential(
        %{
          id: id,
          space: %Uri{} = ref,
          peer_did: peer_did,
          direction: direction,
          hpke_enc: hpke_enc,
          mac_key: mac_key
        } = attrs
      )
      when is_binary(id) and is_binary(peer_did) and direction in ["inbound", "outbound"] and
             is_binary(hpke_enc) and is_binary(mac_key) do
    now = now_iso()
    expires_at = Map.get(attrs, :expires_at)

    Repo.query!(
      """
      INSERT INTO space_sync_credentials (
        id, space_did, space_type, skey, peer_did, direction,
        hpke_enc, mac_key, expires_at, revoked_at, created_at
      )
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, NULL, ?10)
      ON CONFLICT(id) DO UPDATE SET
        hpke_enc = excluded.hpke_enc,
        mac_key = excluded.mac_key,
        expires_at = excluded.expires_at,
        revoked_at = NULL
      """,
      [
        id,
        ref.space_did,
        ref.space_type,
        ref.skey,
        peer_did,
        direction,
        hpke_enc,
        mac_key,
        expires_at,
        now
      ]
    )

    {:ok,
     %{
       id: id,
       space_did: ref.space_did,
       space_type: ref.space_type,
       skey: ref.skey,
       peer_did: peer_did,
       direction: direction,
       hpke_enc: hpke_enc,
       mac_key: mac_key,
       expires_at: expires_at,
       revoked_at: nil,
       created_at: now
     }}
  end

  @doc """
  Fetches a sync credential by id.
  """
  @spec get_sync_credential(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_sync_credential(id) when is_binary(id) do
    case Repo.query!(
           """
           SELECT id, space_did, space_type, skey, peer_did, direction,
                  hpke_enc, mac_key, expires_at, revoked_at, created_at
           FROM space_sync_credentials
           WHERE id = ?1
           LIMIT 1
           """,
           [id]
         ) do
      %{rows: [row]} -> {:ok, credential_map(row)}
      %{rows: []} -> {:error, :not_found}
    end
  end

  @doc """
  Lists active (non-revoked) sync credentials for a space, optionally filtered by
  `:peer_did` and/or `:direction`.
  """
  @spec list_sync_credentials(space_ref(), keyword()) :: [map()]
  def list_sync_credentials(%Uri{} = ref, opts \\ []) do
    peer_did = Keyword.get(opts, :peer_did)
    direction = Keyword.get(opts, :direction)
    include_revoked = Keyword.get(opts, :include_revoked, false)

    {clauses, params} =
      {["space_did = ?1", "space_type = ?2", "skey = ?3"], space_params(ref)}
      |> maybe_clause(not include_revoked, "revoked_at IS NULL")
      |> maybe_param_clause(peer_did, "peer_did = ?")
      |> maybe_param_clause(direction, "direction = ?")

    sql = """
    SELECT id, space_did, space_type, skey, peer_did, direction,
           hpke_enc, mac_key, expires_at, revoked_at, created_at
    FROM space_sync_credentials
    WHERE #{Enum.join(clauses, " AND ")}
    ORDER BY created_at DESC, id DESC
    """

    Repo.query!(sql, params).rows
    |> Enum.map(&credential_map/1)
  end

  @doc """
  Revokes a single sync credential by id and records its jti in the revocation list.
  """
  @spec revoke_sync_credential(space_ref(), String.t()) :: :ok
  def revoke_sync_credential(%Uri{} = ref, id) when is_binary(id) do
    now = now_iso()

    Repo.query!(
      """
      UPDATE space_sync_credentials
      SET revoked_at = ?4
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND id = ?5 AND revoked_at IS NULL
      """,
      space_params(ref) ++ [now, id]
    )

    record_revoked_credential(ref, id, nil)
  end

  @doc """
  Revokes all active sync credentials for a peer in a space and returns their ids.
  """
  @spec revoke_peer_credentials(space_ref(), String.t()) :: [String.t()]
  def revoke_peer_credentials(%Uri{} = ref, peer_did) when is_binary(peer_did) do
    now = now_iso()

    rows =
      Repo.query!(
        """
        SELECT id, expires_at
        FROM space_sync_credentials
        WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
          AND peer_did = ?4 AND revoked_at IS NULL
        """,
        space_params(ref) ++ [peer_did]
      ).rows

    Repo.query!(
      """
      UPDATE space_sync_credentials
      SET revoked_at = ?5
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
        AND peer_did = ?4 AND revoked_at IS NULL
      """,
      space_params(ref) ++ [peer_did, now]
    )

    Enum.map(rows, fn [id, expires_at] ->
      record_revoked_credential(ref, id, expires_at)
      id
    end)
  end

  @doc """
  Records a credential jti as revoked (idempotent).
  """
  @spec record_revoked_credential(space_ref(), String.t(), String.t() | nil) :: :ok
  def record_revoked_credential(%Uri{} = ref, jti, expires_at \\ nil) when is_binary(jti) do
    now = now_iso()

    Repo.query!(
      """
      INSERT INTO space_revoked_credentials (jti, space_did, space_type, skey, revoked_at, expires_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT(jti) DO NOTHING
      """,
      [jti, ref.space_did, ref.space_type, ref.skey, now, expires_at]
    )

    :ok
  end

  @doc """
  Returns true if the credential `jti` has been revoked.
  """
  @spec credential_revoked?(String.t()) :: boolean()
  def credential_revoked?(jti) when is_binary(jti) do
    case Repo.query!(
           """
           SELECT 1 FROM space_revoked_credentials WHERE jti = ?1
           UNION ALL
           SELECT 1 FROM space_sync_credentials WHERE id = ?1 AND revoked_at IS NOT NULL
           LIMIT 1
           """,
           [jti]
         ) do
      %{rows: [[1]]} -> true
      _other -> false
    end
  end

  def credential_revoked?(_jti), do: false

  @doc """
  Creates or updates a syncer registration for a space.
  """
  @spec upsert_registration(space_ref(), String.t(), String.t()) :: {:ok, map()}
  def upsert_registration(%Uri{} = ref, syncer_did, notify_endpoint)
      when is_binary(syncer_did) and is_binary(notify_endpoint) do
    now = now_iso()

    Repo.query!(
      """
      INSERT INTO space_sync_registrations (
        space_did, space_type, skey, syncer_did, notify_endpoint,
        confirmed_at, last_space_rev, created_at, updated_at
      )
      VALUES (?1, ?2, ?3, ?4, ?5, NULL, NULL, ?6, ?6)
      ON CONFLICT(space_did, space_type, skey, syncer_did) DO UPDATE SET
        notify_endpoint = excluded.notify_endpoint,
        updated_at = excluded.updated_at
      """,
      space_params(ref) ++ [syncer_did, notify_endpoint, now]
    )

    get_registration(ref, syncer_did)
  end

  @doc """
  Marks a syncer registration as confirmed.
  """
  @spec confirm_registration(space_ref(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def confirm_registration(%Uri{} = ref, syncer_did) when is_binary(syncer_did) do
    now = now_iso()

    case get_registration(ref, syncer_did) do
      {:ok, _reg} ->
        Repo.query!(
          """
          UPDATE space_sync_registrations
          SET confirmed_at = COALESCE(confirmed_at, ?5), updated_at = ?5
          WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND syncer_did = ?4
          """,
          space_params(ref) ++ [syncer_did, now]
        )

        get_registration(ref, syncer_did)

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  @doc """
  Fetches a single syncer registration.
  """
  @spec get_registration(space_ref(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_registration(%Uri{} = ref, syncer_did) when is_binary(syncer_did) do
    case Repo.query!(
           """
           SELECT space_did, space_type, skey, syncer_did, notify_endpoint,
                  confirmed_at, last_space_rev, created_at, updated_at
           FROM space_sync_registrations
           WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND syncer_did = ?4
           LIMIT 1
           """,
           space_params(ref) ++ [syncer_did]
         ) do
      %{rows: [row]} -> {:ok, registration_map(row)}
      %{rows: []} -> {:error, :not_found}
    end
  end

  @doc """
  Records the last acknowledged space revision for a syncer registration.
  """
  @spec update_registration_space_rev(space_ref(), String.t(), String.t()) :: :ok
  def update_registration_space_rev(%Uri{} = ref, syncer_did, space_rev)
      when is_binary(syncer_did) and is_binary(space_rev) do
    now = now_iso()

    Repo.query!(
      """
      UPDATE space_sync_registrations
      SET last_space_rev = ?5, updated_at = ?6
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND syncer_did = ?4
      """,
      space_params(ref) ++ [syncer_did, space_rev, now]
    )

    :ok
  end

  def update_registration_space_rev(%Uri{} = _ref, _syncer_did, _space_rev), do: :ok

  @doc """
  Lists syncer registrations for a space. Pass `confirmed_only: true` to restrict
  to confirmed registrations.
  """
  @spec list_registrations(space_ref(), keyword()) :: [map()]
  def list_registrations(%Uri{} = ref, opts \\ []) do
    confirmed_only = Keyword.get(opts, :confirmed_only, false)

    where_extra = if confirmed_only, do: " AND confirmed_at IS NOT NULL", else: ""

    Repo.query!(
      """
      SELECT space_did, space_type, skey, syncer_did, notify_endpoint,
             confirmed_at, last_space_rev, created_at, updated_at
      FROM space_sync_registrations
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3#{where_extra}
      ORDER BY syncer_did ASC
      """,
      space_params(ref)
    ).rows
    |> Enum.map(&registration_map/1)
  end

  @doc """
  Deletes a syncer registration for a space.
  """
  @spec delete_registration(space_ref(), String.t()) :: :ok
  def delete_registration(%Uri{} = ref, syncer_did) when is_binary(syncer_did) do
    Repo.query!(
      """
      DELETE FROM space_sync_registrations
      WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3 AND syncer_did = ?4
      """,
      space_params(ref) ++ [syncer_did]
    )

    :ok
  end

  @doc """
  Updates a remote writer's latest observed commit head in `space_writers` and
  advances `spaces.space_rev`. Rejects malformed or far-future TID revisions
  (`:future_rev`) and ignores older/duplicate revisions idempotently.
  """
  @spec upsert_remote_writer(space_ref(), String.t(), String.t(), String.t(), binary() | nil) ::
          {:ok, %{writer: map(), space_rev: String.t(), updated: boolean()}} | {:error, term()}
  def upsert_remote_writer(%Uri{} = ref, writer_did, rev, commit_cid, commit_cbor \\ nil)
      when is_binary(writer_did) and is_binary(rev) and is_binary(commit_cid) do
    with :ok <- validate_remote_rev(rev) do
      Repo.transaction(fn ->
        now = now_iso()
        current_space_rev = do_get_space_rev(ref)

        case get_writer(ref, writer_did) do
          %{rev: existing_rev} = existing when is_binary(existing_rev) and rev <= existing_rev ->
            %{writer: existing, space_rev: current_space_rev || rev, updated: false}

          _other ->
            next_space_rev = next_monotonic_rev(current_space_rev)

            cbor_bytes =
              commit_cbor ||
                CBOR.encode(%{"cid" => commit_cid, "rev" => rev, "did" => writer_did})

            empty_lthash = LtHash.empty()

            Repo.query!(
              """
              INSERT INTO space_writers (
                space_did, space_type, skey, writer_did, rev, space_rev,
                commit_cid, commit_cbor, lthash, removed_at, updated_at
              )
              VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, NULL, ?10)
              ON CONFLICT(space_did, space_type, skey, writer_did) DO UPDATE SET
                rev = excluded.rev,
                space_rev = excluded.space_rev,
                commit_cid = excluded.commit_cid,
                commit_cbor = excluded.commit_cbor,
                removed_at = NULL,
                updated_at = excluded.updated_at
              """,
              space_params(ref) ++
                [writer_did, rev, next_space_rev, commit_cid, cbor_bytes, empty_lthash, now]
            )

            Repo.query!(
              """
              UPDATE spaces
              SET space_rev = ?4, updated_at = ?5
              WHERE space_did = ?1 AND space_type = ?2 AND skey = ?3
              """,
              space_params(ref) ++ [next_space_rev, now]
            )

            writer = get_writer(ref, writer_did)
            %{writer: writer, space_rev: next_space_rev, updated: true}
        end
      end)
    end
  end

  @doc """
  Enqueues an outbound notification in `space_notifications`.
  """
  @spec enqueue_notification(String.t(), String.t(), map(), keyword()) :: {:ok, map()}
  def enqueue_notification(target_pds, endpoint, payload, opts \\ [])
      when is_binary(target_pds) and is_binary(endpoint) and is_map(payload) do
    now = now_iso()
    next_at = Keyword.get(opts, :next_at, now)
    payload_json = JSON.encode!(payload)

    Repo.query!(
      """
      INSERT INTO space_notifications (
        target_pds, endpoint, payload_json, attempts, next_at, last_error, created_at
      )
      VALUES (?1, ?2, ?3, 0, ?4, NULL, ?5)
      """,
      [target_pds, endpoint, payload_json, next_at, now]
    )

    %{rows: [[id]]} = Repo.query!("SELECT last_insert_rowid()", [])

    {:ok,
     %{
       id: id,
       target_pds: target_pds,
       endpoint: endpoint,
       payload: payload,
       payload_json: payload_json,
       attempts: 0,
       next_at: next_at,
       last_error: nil,
       created_at: now
     }}
  end

  @doc """
  Fetches due notifications whose `next_at <= now_iso`.
  """
  @spec due_notifications(String.t() | nil, pos_integer()) :: [map()]
  def due_notifications(as_of \\ nil, limit \\ 50) do
    cutoff = as_of || now_iso()
    clamped = clamp_limit(limit, 50, 200)

    Repo.query!(
      """
      SELECT id, target_pds, endpoint, payload_json, attempts, next_at, last_error, created_at
      FROM space_notifications
      WHERE next_at <= ?1
      ORDER BY next_at ASC, id ASC
      LIMIT ?2
      """,
      [cutoff, clamped]
    ).rows
    |> Enum.map(&notification_map/1)
  end

  @doc """
  Deletes a delivered notification row by id.
  """
  @spec mark_notification_delivered(integer()) :: :ok
  def mark_notification_delivered(id) when is_integer(id) do
    delete_notification(id)
  end

  @doc """
  Deletes a notification row by id.
  """
  @spec delete_notification(integer()) :: :ok
  def delete_notification(id) when is_integer(id) do
    Repo.query!("DELETE FROM space_notifications WHERE id = ?1", [id])
    :ok
  end

  @doc """
  Updates a notification row with incremented attempt count, next retry timestamp,
  and last error reason.
  """
  @spec reschedule_notification(integer(), non_neg_integer(), String.t(), String.t() | nil) :: :ok
  def reschedule_notification(id, attempts, next_at, last_error)
      when is_integer(id) and is_integer(attempts) and is_binary(next_at) do
    Repo.query!(
      """
      UPDATE space_notifications
      SET attempts = ?2, next_at = ?3, last_error = ?4
      WHERE id = ?1
      """,
      [id, attempts, next_at, last_error]
    )

    :ok
  end

  @doc """
  Purges notifications older than the given ISO8601 cutoff timestamp for an endpoint
  (or all endpoints if `endpoint` is nil).
  """
  @spec purge_expired_notifications(String.t(), String.t() | nil) :: non_neg_integer()
  def purge_expired_notifications(cutoff_iso, endpoint \\ nil) when is_binary(cutoff_iso) do
    result =
      if is_binary(endpoint) do
        Repo.query!(
          "DELETE FROM space_notifications WHERE endpoint = ?1 AND created_at < ?2",
          [endpoint, cutoff_iso]
        )
      else
        Repo.query!(
          "DELETE FROM space_notifications WHERE created_at < ?1",
          [cutoff_iso]
        )
      end

    result.num_rows
  end

  defp validate_remote_rev(rev) do
    case Tid.timestamp_us(rev) do
      {:ok, ts_us} ->
        if ts_us > System.system_time(:microsecond) + 300_000_000 do
          {:error, :future_rev}
        else
          :ok
        end

      :error ->
        {:error, :invalid_request}
    end
  end

  defp next_monotonic_rev(nil), do: Tid.next_str()
  defp next_monotonic_rev(current) when is_binary(current), do: Tid.next_str(current)

  defp maybe_clause({clauses, params}, true, clause), do: {clauses ++ [clause], params}
  defp maybe_clause(acc, false, _clause), do: acc

  defp maybe_param_clause({clauses, params}, nil, _template), do: {clauses, params}

  defp maybe_param_clause({clauses, params}, value, template) do
    idx = length(params) + 1
    {clauses ++ [template <> Integer.to_string(idx)], params ++ [value]}
  end

  defp credential_map([
         id,
         space_did,
         space_type,
         skey,
         peer_did,
         direction,
         hpke_enc,
         mac_key,
         expires_at,
         revoked_at,
         created_at
       ]) do
    %{
      id: id,
      space_did: space_did,
      space_type: space_type,
      skey: skey,
      peer_did: peer_did,
      direction: direction,
      hpke_enc: hpke_enc,
      mac_key: mac_key,
      expires_at: expires_at,
      revoked_at: revoked_at,
      created_at: created_at
    }
  end

  defp registration_map([
         space_did,
         space_type,
         skey,
         syncer_did,
         notify_endpoint,
         confirmed_at,
         last_space_rev,
         created_at,
         updated_at
       ]) do
    %{
      space_did: space_did,
      space_type: space_type,
      skey: skey,
      syncer_did: syncer_did,
      notify_endpoint: notify_endpoint,
      confirmed_at: confirmed_at,
      last_space_rev: last_space_rev,
      created_at: created_at,
      updated_at: updated_at
    }
  end

  defp notification_map([
         id,
         target_pds,
         endpoint,
         payload_json,
         attempts,
         next_at,
         last_error,
         created_at
       ]) do
    %{
      id: id,
      target_pds: target_pds,
      endpoint: endpoint,
      payload_json: payload_json,
      payload: JSON.decode!(payload_json),
      attempts: attempts,
      next_at: next_at,
      last_error: last_error,
      created_at: created_at
    }
  end
end
