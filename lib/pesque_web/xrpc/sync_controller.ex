defmodule PesqueWeb.Xrpc.SyncController do
  use Phoenix.Controller, formats: [:json]

  require Logger

  alias Pesque.Accounts
  alias Pesque.Blob
  alias Pesque.Car
  alias Pesque.CID
  alias Pesque.Repo
  alias Pesque.RepoStore
  alias Pesque.Space.BlobGuard
  alias PesqueWeb.Xrpc
  alias PesqueWeb.Xrpc.Params

  @max_get_blocks_cids 1_000

  def get_repo(conn, %{"since" => _since}) do
    Xrpc.error(conn, 400, "InvalidRequest", "since is not supported")
  end

  def get_repo(conn, %{"did" => did}) do
    case served_repo(did) do
      {:ok, did} ->
        {:ok, result} =
          Repo.transaction(
            fn ->
              case RepoStore.get_meta("commit:" <> did) do
                nil ->
                  {:error, :no_commit}

                commit ->
                  with {:ok, root} <- parse_cid(commit),
                       {:ok, cids} <- repo_blocks(did, commit) do
                    {:ok, stream_car(conn, root, cids, did)}
                  end
              end
            end,
            mode: :deferred
          )

        case result do
          {:ok, conn} ->
            conn

          {:error, :no_commit} ->
            Xrpc.error(conn, 404, "RepoNotFound", "repo has no commits yet")

          :error ->
            Xrpc.error(conn, 500, "InternalServerError", "stored repo could not be decoded")

          {:error, :corrupt_block} ->
            Xrpc.error(
              conn,
              500,
              "InternalServerError",
              "a stored block could not be decoded"
            )

          {:error, :missing_block} ->
            Xrpc.error(conn, 500, "InternalServerError", "stored repo is missing a block")
        end

      {:error, reason} ->
        sync_error(conn, reason)
    end
  end

  def get_repo(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "did is required")
  end

  def get_latest_commit(conn, %{"did" => did}) do
    case served_repo(did) do
      {:ok, did} ->
        case {RepoStore.get_meta("commit:" <> did), RepoStore.get_meta("rev:" <> did)} do
          {cid, rev} when is_binary(cid) and is_binary(rev) ->
            json(conn, %{"cid" => cid, "rev" => rev})

          _ ->
            Xrpc.error(conn, 404, "RepoNotFound", "repo has no commits")
        end

      {:error, reason} ->
        sync_error(conn, reason)
    end
  end

  def get_latest_commit(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "did is required")
  end

  # Blocks named by CID, for a consumer already walking a repo it fetched from
  # somewhere else: intermediate MST nodes, a record it holds a hash for, the
  # commit itself.
  #
  # The roots list is the commit CID alone, so the CAR names the state the
  # blocks belong to and a consumer can tell which repo version it is holding
  # without trusting the request. The commit's own bytes are not repeated: a
  # consumer that knows a CID already has the block, and asking for it again
  # is how a client says so.
  #
  # One CID this repo does not hold answers BlockNotFound for the whole
  # request rather than a CAR of the rest. A partial CAR is indistinguishable
  # from a repo that has nothing else, so a mirror would record a block as
  # absent when the truth is that it was not sent. The lexicon names the error
  # for exactly this case.
  def get_blocks(conn, %{"did" => did} = params) do
    with {:ok, cid_strings} <- requested_cids(conn, params),
         {:ok, did} <- served_repo(did) do
      serve_blocks(conn, did, cid_strings)
    else
      {:error, reason} -> sync_error(conn, reason)
    end
  end

  def get_blocks(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "did and cids are required")
  end

  # One record, as the blocks that place it: the record block and the MST path
  # from the current root down to it. The path is what a mirror needs, since
  # the record block on its own says nothing about where in the repo it sits.
  def get_record(conn, %{"did" => did, "collection" => collection, "rkey" => rkey}) do
    case served_repo(did) do
      {:ok, did} -> serve_record(conn, did, collection, rkey)
      {:error, reason} -> sync_error(conn, reason)
    end
  end

  def get_record(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "did, collection and rkey are required")
  end

  # getBlob is public by lexicon: a blob is bytes anyone may fetch, and the
  # CID that names it sits inside a record anyone may read. What it serves is
  # attacker-chosen though, so the response pins down what a browser may do
  # with it. content-disposition is the one that matters and is not in the
  # spec: attachment is what stops a text/html blob from rendering as a
  # document from this server's origin. put_resp_header replaces rather than
  # appends, so the policy here is the one that ships, not the global one
  # from SecurityHeaders.
  def get_blob(conn, %{"did" => did, "cid" => cid}) do
    case served_repo(did) do
      {:ok, did} ->
        case Blob.parse_cid(cid) do
          {:ok, blob_cid} ->
            if BlobGuard.space_only_blob?(did, CID.to_string(blob_cid)) do
              Xrpc.error(conn, :not_found)
            else
              send_blob(conn, did, blob_cid)
            end

          {:error, _reason} ->
            Xrpc.error(conn, 400, "InvalidRequest", "cid is not a blob CID")
        end

      {:error, reason} ->
        sync_error(conn, reason)
    end
  end

  def get_blob(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "did and cid are required")
  end

  # What a Relay or a crawling AppView asks before mirroring: account activity
  # and the rev, if the repo has been initialized.
  def get_repo_status(conn, %{"did" => did}) do
    case Accounts.repo_did(did) do
      {:ok, did} ->
        json(conn, repo_status(did))

      {:error, _reason} ->
        Xrpc.error(conn, 404, "RepoNotFound", "unknown repo")
    end
  end

  def get_repo_status(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "did is required")
  end

  # Account activity and repo initialization are independent facts. A
  # headless active import placeholder is active without having a rev yet.
  defp repo_status(did) do
    active = Accounts.repo_active?(did)
    rev = RepoStore.get_meta("rev:" <> did)

    status =
      if active do
        %{"did" => did, "active" => true}
      else
        %{"did" => did, "active" => false, "status" => "deactivated"}
      end

    if is_binary(rev), do: Map.put(status, "rev", rev), else: status
  end

  # The whole-server enumeration. cursor is an offset the caller sends back
  # verbatim, matching listRecords, so one paging shape is one thing to learn.
  def list_repos(conn, params) do
    {limit, offset} = Params.page(params, 500, 1000)

    dids = Accounts.hosted_dids(limit + 1, offset)
    heads = RepoStore.all_repo_heads()
    deactivated = Accounts.deactivated_dids()

    repos =
      dids
      |> Enum.take(limit)
      |> Enum.flat_map(&repo_entry(&1, heads, deactivated))

    reply =
      %{"repos" => repos}
      |> Params.put_cursor(dids, limit, offset)

    json(conn, reply)
  end

  def list_repos_by_collection(conn, %{"collection" => collection} = params)
      when is_binary(collection) and collection != "" do
    limit =
      case Map.fetch(params, "limit") do
        :error ->
          500

        {:ok, value} ->
          case Params.int(value) do
            n when is_integer(n) -> n
            _ -> 0
          end
      end
      |> max(1)
      |> min(2000)

    cursor =
      case params["cursor"] do
        value when is_binary(value) and value != "" -> value
        _ -> nil
      end

    dids = RepoStore.repos_by_collection(collection, cursor, limit + 1)
    repos = Enum.take(dids, limit)

    reply = %{"repos" => Enum.map(repos, &%{"did" => &1})}
    reply = if length(dids) > limit, do: Map.put(reply, "cursor", List.last(repos)), else: reply

    json(conn, reply)
  end

  def list_repos_by_collection(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "collection is required")
  end

  defp repo_entry(did, heads, deactivated) do
    case Map.get(heads, did) do
      %{rev: rev, head: head} when is_binary(rev) and is_binary(head) ->
        if MapSet.member?(deactivated, did) do
          [
            %{
              "did" => did,
              "head" => head,
              "rev" => rev,
              "active" => false,
              "status" => "deactivated"
            }
          ]
        else
          [%{"did" => did, "head" => head, "rev" => rev, "active" => true}]
        end

      _ ->
        []
    end
  end

  # The blob CIDs this server holds for a repo. Public by lexicon: the CIDs are
  # already public through the records that reference them, and a mirror asks
  # this to learn what it still has to fetch. `since` names a revision to list
  # from, which this server does not track blob insertion against, so it is
  # refused rather than silently ignored.
  #
  # A deactivated repo still resolves, because a caller has to be told it is
  # deactivated rather than not found: served_repo/1 answers both, and each is
  # the lexicon error the caller expects.
  def list_blobs(conn, %{"since" => _since}) do
    Xrpc.error(conn, 400, "InvalidRequest", "since is not supported")
  end

  def list_blobs(conn, %{"did" => did} = params) do
    case served_repo(did) do
      {:ok, did} ->
        {limit, offset} = Params.page(params, 500, 1000)

        cids =
          case BlobGuard.space_only_cids(did) do
            [] -> RepoStore.blob_cids(did, limit + 1, offset)
            excluded -> RepoStore.blob_cids(did, limit + 1, offset, excluded)
          end

        reply =
          %{"cids" => Enum.take(cids, limit)}
          |> Params.put_cursor(cids, limit, offset)

        json(conn, reply)

      {:error, reason} ->
        sync_error(conn, reason)
    end
  end

  def list_blobs(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "did is required")
  end

  defp send_blob(conn, did, cid) do
    case Blob.fetch(did, cid) do
      {:ok, bytes, mime_type} ->
        conn
        |> put_resp_header("content-type", mime_type || "application/octet-stream")
        |> put_resp_header("content-length", Integer.to_string(byte_size(bytes)))
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_header(
          "content-disposition",
          ~s(attachment; filename="#{CID.to_string(cid)}")
        )
        |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
        |> send_resp(200, bytes)

      {:error, reason} ->
        Xrpc.error(conn, reason)
    end
  end

  # The CAR the lexicon names for every block endpoint, served exactly as
  # getRepo serves it: one content type, one body.
  defp send_stored_car(conn, root, stored) do
    case parse_blocks(stored) do
      {:ok, blocks} ->
        conn
        |> put_resp_content_type("application/vnd.ipld.car")
        |> send_resp(200, Car.encode([root], blocks))

      :error ->
        Xrpc.error(conn, 500, "InternalServerError", "stored repo could not be decoded")
    end
  end

  # getRepo streams: a repo is the one CAR whose size the server does not know
  # in advance, and building it in memory made every mirror a full copy of the
  # repo in one allocation. The blocks arrive in Car.stream/2's order from the
  # same store call, so the bytes on the wire are what send_stored_car/3 would have
  # written for the same repo.
  #
  # Everything that can be wrong is decided before the first chunk: an unknown
  # repo, a repo with no commit, a commit CID that does not parse, a stored CID
  # that does not parse, and a commit block that is not stored. A chunked
  # response has no way to answer any of those as JSON once the header is out,
  # so they are all resolved first and a failure is an ordinary error response.
  defp stream_car(conn, root, cids, did) do
    conn =
      conn
      |> put_resp_content_type("application/vnd.ipld.car")
      |> send_chunked(200)

    Enum.reduce_while(Car.stream([root], repo_block_stream(did, cids)), conn, &send_chunk/2)
  end

  # Blocks are read a batch at a time as the response advances, so what is in
  # memory is the batch rather than the repo. The batch size is the one
  # RepoStore.blocks_by_cids/2 already chunks on, so no new tuning knob: SQLite
  # caps the bound variables in an IN clause, and reading past that cap in a
  # larger batch is not a choice this stream gets to make.
  defp repo_block_stream(did, cids) do
    cids
    |> Enum.chunk_every(500)
    |> Stream.flat_map(fn batch ->
      strings = Enum.map(batch, &CID.to_string/1)
      stored = RepoStore.blocks_by_cids(did, strings)
      Enum.map(batch, &{&1, stored_block(stored, CID.to_string(&1))})
    end)
  end

  # repo_blocks/2 checked that every CID is still there, so a nil here is a
  # block swept between that check and this read. It cannot be answered as JSON
  # once the header is out, so the stream stops: a truncated CAR is refused
  # rather than completed with a block the repo cannot produce.
  defp stored_block(stored, cid_string) do
    case stored[cid_string] do
      nil -> raise "block #{cid_string} disappeared mid-stream"
      data -> data
    end
  end

  defp send_chunk(iodata, conn) do
    case chunk(conn, iodata) do
      {:ok, conn} -> {:cont, conn}
      {:error, _reason} -> {:halt, conn}
    end
  end

  # Every stored CID, parsed and ordered, with the commit block checked to still
  # be there. The payloads are not read here: this is the list a CAR's block
  # order is decided from, and pulling them would put the whole repo back in
  # memory.
  #
  # The ordering is Car's, applied here so the sections come out in the order
  # encode/2 would have written them. A CAR whose block order changed would be a
  # different byte string, and a consumer that hashes or dedupes the response
  # would see a different repo.
  #
  # A named block that is not stored is an error here rather than a skipped
  # section. A CAR that silently dropped the commit is indistinguishable from a
  # repo that has no commits, which is the failure getBlocks already refuses.
  # Checking it up front is what lets it still be a JSON answer: once the header
  # is out, nothing can be.
  defp repo_blocks(did, commit) do
    with {:ok, cids} <- parse_cids(RepoStore.block_cids(did)) do
      if root_stored?(commit, cids) do
        {:ok, cids}
      else
        {:error, :missing_block}
      end
    end
  end

  # The commit is named by a meta row and the rest of the repo by nothing at
  # all, so the commit block is the one that can be named and not stored: a
  # meta row outlives the block it names. The rest of the blocks are the table
  # contents themselves, so listing the CIDs already is the list of what exists
  # and there is nothing to check them against.
  defp root_stored?(commit, cids) do
    Enum.any?(cids, &(CID.to_string(&1) == commit))
  end

  defp parse_cids(cid_strings) do
    Enum.reduce_while(cid_strings, {:ok, []}, fn cid_string, {:ok, acc} ->
      case parse_cid(cid_string) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, acc |> Enum.reverse() |> sort_cids()}
      :error -> {:error, :corrupt_block}
    end
  end

  defp sort_cids(cids), do: Enum.sort_by(cids, &CID.to_bytes/1)

  # The commit is the root because it is the only block a consumer of any of
  # these endpoints is guaranteed to have: getRepo roots it the same way.
  defp commit_root(did) do
    case RepoStore.get_meta("commit:" <> did) do
      nil -> {:error, :no_commit}
      commit -> parse_cid(commit)
    end
  end

  defp serve_blocks(conn, did, cid_strings) do
    with {:ok, root} <- commit_root(did) do
      max_bytes = Pesque.sync_blocks_max_bytes()
      stats = RepoStore.block_stats(did, cid_strings)

      cond do
        stats.count != length(cid_strings) ->
          sync_error(conn, :block_not_found)

        stats.bytes > max_bytes ->
          get_blocks_too_large(conn)

        true ->
          stored = RepoStore.blocks_by_cids(did, cid_strings)

          cond do
            map_size(stored) != length(cid_strings) ->
              sync_error(conn, :block_not_found)

            block_payload_size(stored) > max_bytes ->
              get_blocks_too_large(conn)

            true ->
              send_stored_car(conn, root, stored)
          end
      end
    else
      {:error, reason} -> sync_error(conn, reason)
      :error -> Xrpc.error(conn, 500, "InternalServerError", "stored repo could not be decoded")
    end
  end

  defp get_blocks_too_large(conn) do
    Xrpc.error(conn, 400, "InvalidRequest", "requested blocks exceed the byte limit")
  end

  defp block_payload_size(stored) do
    Enum.reduce(stored, 0, fn {_cid, data}, size -> size + byte_size(data) end)
  end

  defp serve_record(conn, did, collection, rkey) do
    with {:ok, root} <- commit_root(did) do
      case RepoStore.get_record(did, collection, rkey) do
        nil ->
          sync_error(conn, :record_not_found)

        %{} ->
          case RepoStore.blocks_for_key(did, "#{collection}/#{rkey}") do
            {:ok, blocks} -> send_stored_car(conn, root, Map.new(blocks))
            {:error, reason} -> sync_error(conn, reason)
          end
      end
    else
      {:error, reason} -> sync_error(conn, reason)
      :error -> Xrpc.error(conn, 500, "InternalServerError", "stored repo could not be decoded")
    end
  end

  # A CID the tree cannot reach is not a client fault: the records table says
  # the record exists, so a walk that fails to find it means the stored blocks
  # disagree with each other.
  defp sync_error(conn, :record_not_found),
    do: Xrpc.error(conn, 400, "RecordNotFound", "no record at that key")

  defp sync_error(conn, :block_not_found),
    do: Xrpc.error(conn, 404, "BlockNotFound", "no stored block at one of the given CIDs")

  defp sync_error(conn, :no_root),
    do: Xrpc.error(conn, 500, "InternalServerError", "the stored tree does not reach that record")

  # The MST walk answering :not_found means the records table and the stored
  # blocks disagree, which is the same server-side inconsistency as :no_root,
  # not an unknown repo: served_repo/1 already answered that as :repo_not_found.
  defp sync_error(conn, :not_found), do: sync_error(conn, :no_root)

  defp sync_error(conn, :no_commit),
    do: Xrpc.error(conn, 404, "RepoNotFound", "repo has no commits yet")

  defp sync_error(conn, :repo_not_found),
    do: Xrpc.error(conn, 400, "RepoNotFound", "unknown repo")

  defp sync_error(conn, :deactivated),
    do: Xrpc.error(conn, 400, "RepoDeactivated", "the repo is deactivated")

  defp sync_error(conn, :invalid_cids),
    do: Xrpc.error(conn, 400, "InvalidRequest", "cids must be an array of CID strings")

  defp sync_error(conn, :too_many_cids),
    do: Xrpc.error(conn, 400, "InvalidRequest", "cids must not contain more than 1000 entries")

  defp sync_error(conn, :corrupt),
    do: Xrpc.error(conn, 500, "InternalServerError", "stored repo could not be walked")

  # A deactivated repo still resolves: getRepoStatus and checkAccountStatus have
  # to be able to say so. What it no longer does is serve blocks.
  defp served_repo(identifier) do
    case Accounts.repo_did(identifier) do
      {:ok, did} ->
        if Accounts.repo_active?(did), do: {:ok, did}, else: {:error, :deactivated}

      {:error, _reason} ->
        {:error, :repo_not_found}
    end
  end

  # One cids parameter carries one CID, a repeated one carries an array, and
  # [] carries an array too. Which of those a client sends is not ours to
  # decide, so all three spellings are the same request.
  # The lexicon declares cids as an array, and the reference client writes an
  # array as repeated parameters rather than as cids[], so the parsed params
  # hold only the last one. The raw query string is the last place the whole
  # array is still there; the parsed shape covers a client that spelled it the
  # other way, or that sent one CID.
  defp requested_cids(conn, params) do
    repeated =
      conn.query_string
      |> String.split("&", trim: true)
      |> Enum.flat_map(fn
        "cids=" <> value -> [URI.decode_www_form(value)]
        _ -> []
      end)

    cond do
      repeated != [] -> validate_cids(repeated)
      is_list(params["cids"]) -> validate_cids(params["cids"])
      is_binary(params["cids"]) -> validate_cids([params["cids"]])
      true -> {:error, :invalid_cids}
    end
  end

  defp validate_cids(cids) do
    if cids != [] and Enum.all?(cids, &(is_binary(&1) and &1 != "")) do
      unique_cids = Enum.uniq(cids)

      if length(unique_cids) > @max_get_blocks_cids do
        {:error, :too_many_cids}
      else
        {:ok, unique_cids}
      end
    else
      {:error, :invalid_cids}
    end
  end

  defp parse_blocks(stored) do
    Enum.reduce_while(stored, {:ok, %{}}, fn {cid, data}, {:ok, acc} ->
      case parse_cid(cid) do
        {:ok, parsed} -> {:cont, {:ok, Map.put(acc, parsed, data)}}
        :error -> {:halt, :error}
      end
    end)
  end

  # The same store-level corruption decode_record/1 in RepoController answers
  # 500 for, so the two agree: a stored CID that does not parse is not a client
  # fault, and the string in the log is what ties the bad row back to storage.
  defp parse_cid(cid) do
    {:ok, CID.parse(cid)}
  rescue
    e ->
      Logger.error("parsing stored cid #{cid} failed: #{Exception.message(e)}")
      :error
  end
end
