defmodule PesqueWeb.Xrpc.SpaceController do
  use Phoenix.Controller, formats: [:json]

  alias Pesque.Space
  alias Pesque.Space.Mac
  alias PesqueWeb.Xrpc
  alias PesqueWeb.Xrpc.Errors

  plug PesqueWeb.Plugs.SpaceAuth,
       [mode: :oauth_only]
       when action in [
              :create_space,
              :get_space,
              :update_space,
              :delete_space,
              :list_spaces,
              :remove_writer,
              :create_record,
              :put_record,
              :delete_record,
              :apply_writes,
              :clear_records,
              :put_members,
              :remove_members,
              :list_members,
              :get_delegation_token,
              :import_repo,
              :export_space_meta,
              :import_space_meta
            ]

  plug PesqueWeb.Plugs.SpaceAuth,
       [mode: :oauth_or_credential]
       when action in [
              :get_record,
              :list_records,
              :get_blob,
              :list_blobs,
              :list_writers,
              :get_latest_commit,
              :get_repo,
              :list_repo_ops
            ]

  plug PesqueWeb.Plugs.SpaceAuth,
       [mode: :federated_or_oauth, allow_body_delegation: true]
       when action in [:authorize_space_sync]

  plug PesqueWeb.Plugs.SpaceAuth,
       [mode: :federated_or_oauth]
       when action in [
              :notify_repo_update,
              :notify_space_update,
              :confirm_registration,
              :notify_credentials_revoked
            ]

  plug PesqueWeb.Plugs.RateLimit,
       [bucket: :write, limit: 600, window: 300_000, scope: :account]
       when action in [
              :create_space,
              :update_space,
              :delete_space,
              :remove_writer,
              :create_record,
              :put_record,
              :delete_record,
              :apply_writes,
              :clear_records,
              :put_members,
              :remove_members,
              :import_repo,
              :import_space_meta
            ]

  def create_space(conn, params) do
    attrs = %{
      space_type: params["spaceType"] || params["type"],
      skey: params["skey"],
      policy: params["policy"]
    }

    case Space.create_space(actor(conn), attrs) do
      {:ok, result} ->
        json(conn, %{"space" => encode(field(result, :space))})

      {:error, reason} ->
        space_error(conn, reason)
    end
  end

  def get_space(conn, params) do
    with {:ok, space} <- required(params, "space") do
      case Space.get_space(actor(conn), space) do
        {:ok, result} ->
          json(conn, %{
            "space" => encode(field(result, :space)),
            "policy" => encode(field(result, :policy))
          })

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space is required")
    end
  end

  def update_space(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, policy} <- required_map(params, "policy") do
      case Space.update_space(actor(conn), space, policy) do
        {:ok, result} ->
          json(conn, %{
            "space" => encode(field(result, :space)),
            "policy" => encode(field(result, :policy))
          })

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space and policy are required")
    end
  end

  def delete_space(conn, params) do
    with {:ok, space} <- required(params, "space") do
      case Space.delete_space(actor(conn), space) do
        :ok -> json(conn, %{})
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space is required")
    end
  end

  def list_spaces(conn, params) do
    with {:ok, limit} <- limit_param(params) do
      opts = %{
        type: params["type"],
        authority: params["authority"],
        limit: limit,
        cursor: params["cursor"]
      }

      case Space.list_spaces(actor(conn), opts) do
        {:ok, result} ->
          response = %{"spaces" => encode(field(result, :spaces) || [])}
          response = put_cursor(response, field(result, :cursor))
          json(conn, response)

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "limit must be between 1 and 100")
    end
  end

  def remove_writer(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, writer} <- required_any(params, ["writer", "did"]) do
      case Space.remove_writer(actor(conn), space, writer) do
        {:ok, result} ->
          json(conn, %{"removed" => removed?(field(result, :removed))})

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space and writer are required")
    end
  end

  def create_record(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, collection} <- required(params, "collection") do
      attrs = %{
        space: space,
        repo: repo,
        collection: collection,
        rkey: optional_string(params, "rkey"),
        record: params["record"],
        swap_cid: optional_string(params, "swapCid")
      }

      case Space.create_record(actor(conn), attrs) do
        {:ok, result} -> record_response(conn, result)
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space, repo and collection are required")
    end
  end

  def put_record(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, collection} <- required(params, "collection"),
         {:ok, rkey} <- required(params, "rkey"),
         {:ok, record} <- required_map(params, "record") do
      attrs = %{
        space: space,
        repo: repo,
        collection: collection,
        rkey: rkey,
        record: record,
        swap_cid: optional_string(params, "swapCid")
      }

      case Space.put_record(actor(conn), attrs) do
        {:ok, result} -> record_response(conn, result)
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space, repo, collection, rkey and record are required")
    end
  end

  def delete_record(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, collection} <- required(params, "collection"),
         {:ok, rkey} <- required(params, "rkey") do
      attrs = %{
        space: space,
        repo: repo,
        collection: collection,
        rkey: rkey,
        swap_cid: optional_string(params, "swapCid")
      }

      case Space.delete_record(actor(conn), attrs) do
        :ok -> json(conn, %{})
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space, repo, collection and rkey are required")
    end
  end

  def apply_writes(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, writes} <- required_list(params, "writes") do
      attrs = %{
        space: space,
        repo: repo,
        writes: Enum.map(writes, &normalize_write/1)
      }

      case Space.apply_writes(actor(conn), attrs) do
        {:ok, result} ->
          json(conn, %{"results" => encode(field(result, :results) || [])})

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space, repo and writes are required")
    end
  end

  def clear_records(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo") do
      case Space.clear_records(actor(conn), %{space: space, repo: repo}) do
        :ok -> json(conn, %{})
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space and repo are required")
    end
  end

  def get_record(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, collection} <- required(params, "collection"),
         {:ok, rkey} <- required(params, "rkey") do
      attrs = %{
        space: space,
        repo: repo,
        collection: collection,
        rkey: rkey,
        cid: optional_string(params, "cid")
      }

      case Space.get_record(actor(conn), attrs) do
        {:ok, result} -> record_json(conn, result)
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space, repo, collection and rkey are required")
    end
  end

  def list_records(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, collection} <- required(params, "collection"),
         {:ok, limit} <- limit_param(params) do
      attrs = %{
        space: space,
        repo: repo,
        collection: collection,
        limit: limit,
        cursor: params["cursor"],
        reverse: boolean_param(params, "reverse"),
        exclude_values: boolean_param(params, "excludeValues")
      }

      case Space.list_records(actor(conn), attrs) do
        {:ok, result} ->
          response = %{"records" => encode(field(result, :records) || [])}
          response = put_cursor(response, field(result, :cursor))
          json(conn, response)

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space, repo and collection are required")
    end
  end

  def get_blob(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, cid} <- required(params, "cid") do
      case Space.get_blob(actor(conn), %{space: space, repo: repo, cid: cid}) do
        {:ok, result} ->
          conn
          |> put_resp_content_type(field(result, :mime_type), nil)
          |> put_resp_header("x-content-type-options", "nosniff")
          |> send_resp(200, field(result, :bytes))

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space, repo and cid are required")
    end
  end

  def list_blobs(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, limit} <- limit_param(params) do
      attrs = %{space: space, repo: repo, limit: limit, cursor: params["cursor"]}

      case Space.list_blobs(actor(conn), attrs) do
        {:ok, result} ->
          response = %{"cids" => encode(field(result, :cids) || [])}
          response = put_cursor(response, field(result, :cursor))
          json(conn, response)

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space and repo are required")
    end
  end

  def put_members(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, members} <- required_list(params, "members") do
      case Space.put_members(actor(conn), space, members) do
        {:ok, result} ->
          json(conn, %{"removedWriters" => encode(field(result, :removed_writers) || [])})

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space and members are required")
    end
  end

  def remove_members(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, dids} <- required_any_list(params, ["dids", "members"]) do
      case Space.remove_members(actor(conn), space, dids) do
        {:ok, result} ->
          json(conn, %{"removedWriters" => encode(field(result, :removed_writers) || [])})

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space and dids are required")
    end
  end

  def list_members(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, limit} <- limit_param(params) do
      opts = %{limit: limit, cursor: params["cursor"]}

      case Space.list_members(actor(conn), space, opts) do
        {:ok, result} ->
          response = %{"members" => encode(field(result, :members) || [])}
          response = put_cursor(response, field(result, :cursor))
          json(conn, response)

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space is required")
    end
  end

  def get_delegation_token(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, aud} <- required(params, "aud"),
         {:ok, ttl} <- optional_integer(params, "ttl") do
      attrs = %{
        space: space,
        aud: aud,
        ttl: ttl,
        role: optional_string(params, "role"),
        scope: optional_string(params, "scope")
      }

      case Space.get_delegation_token(actor(conn), attrs) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space and aud are required, and ttl must be an integer")
    end
  end

  def authorize_space_sync(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, ttl} <- optional_integer(params, "ttl") do
      attrs = %{
        space: space,
        syncer: optional_any(params, ["syncer", "peer", "peerDid"]),
        delegation_token: optional_string(params, "delegationToken"),
        cnf_kid: optional_any(params, ["cnfKid", "key", "publicKey"]),
        notify_endpoint: optional_string(params, "notifyEndpoint"),
        ttl: ttl
      }

      case Space.authorize_space_sync(actor(conn), attrs) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space is required and ttl must be an integer")
    end
  end

  def list_writers(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, limit} <- limit_param(params) do
      attrs = %{space: space, cursor: optional_string(params, "cursor"), limit: limit}

      case Space.list_writers(actor(conn), attrs) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space is required and limit must be between 1 and 100")
    end
  end

  def get_latest_commit(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo") do
      attrs = %{space: space, repo: repo}

      case Space.get_latest_commit(actor(conn), attrs,
             accept_signature: accept_signature_header(conn)
           ) do
        {:ok, result, mac_headers} ->
          conn
          |> put_mac_headers(mac_headers)
          |> json(encode(result))

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space and repo are required")
    end
  end

  def get_repo(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo") do
      attrs = %{space: space, repo: repo, since: optional_string(params, "since")}

      if star_requested?(conn, params) do
        case Space.export_repo_star(actor(conn), attrs,
               accept_signature: accept_signature_header(conn)
             ) do
          {:ok, result, mac_headers} ->
            conn
            |> put_mac_headers(mac_headers)
            |> put_resp_header("content-type", "application/vnd.dasl.star")
            |> send_resp(200, field(result, :star))

          {:error, reason} ->
            space_error(conn, reason)
        end
      else
        case Space.get_repo(actor(conn), attrs, accept_signature: accept_signature_header(conn)) do
          {:ok, result, mac_headers} ->
            conn
            |> put_mac_headers(mac_headers)
            |> put_resp_header("content-type", "application/vnd.ipld.car")
            |> send_resp(200, field(result, :car))

          {:error, reason} ->
            space_error(conn, reason)
        end
      end
    else
      :error -> invalid_request(conn, "space and repo are required")
    end
  end

  def import_repo(conn, params) do
    with {:ok, body, conn} <- read_import_body(conn) do
      case Space.import_repo(actor(conn), body, space: optional_string(params, "space")) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      {:error, status, name, message} -> Xrpc.error(conn, status, name, message)
    end
  end

  def export_space_meta(conn, params) do
    with {:ok, space} <- required(params, "space") do
      case Space.export_space_meta(actor(conn), %{space: space}) do
        {:ok, result} ->
          conn
          |> put_resp_header("content-type", "application/vnd.dasl.star")
          |> send_resp(200, field(result, :star))

        {:error, reason} ->
          space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space is required")
    end
  end

  def import_space_meta(conn, params) do
    with {:ok, body, conn} <- read_import_body(conn) do
      case Space.import_space_meta(actor(conn), body, space: optional_string(params, "space")) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      {:error, status, name, message} -> Xrpc.error(conn, status, name, message)
    end
  end

  def list_repo_ops(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, limit} <- limit_param(params) do
      attrs = %{
        space: space,
        repo: repo,
        since: optional_string(params, "since"),
        cursor: optional_string(params, "cursor"),
        limit: limit
      }

      case Space.list_repo_ops(actor(conn), attrs) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space and repo are required")
    end
  end

  def notify_repo_update(conn, params) do
    with {:ok, space} <- required(params, "space"),
         {:ok, repo} <- required(params, "repo"),
         {:ok, rev} <- required(params, "rev"),
         {:ok, commit_cid} <- required(params, "commitCid") do
      attrs = %{
        space: space,
        repo: repo,
        rev: rev,
        commit_cid: commit_cid,
        commit_cbor: optional_string(params, "commitCbor")
      }

      case Space.notify_repo_update(actor(conn), attrs) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space, repo, rev and commitCid are required")
    end
  end

  def notify_space_update(conn, params) do
    with {:ok, space} <- required(params, "space") do
      attrs = %{
        space: space,
        space_rev: optional_string(params, "spaceRev"),
        syncer: optional_string(params, "syncer")
      }

      case Space.notify_space_update(actor(conn), attrs) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space is required")
    end
  end

  def confirm_registration(conn, params) do
    with {:ok, space} <- required(params, "space") do
      attrs = %{space: space, syncer: optional_string(params, "syncer")}

      case Space.confirm_registration(actor(conn), attrs) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space is required")
    end
  end

  def notify_credentials_revoked(conn, params) do
    with {:ok, space} <- required(params, "space") do
      attrs = %{
        space: space,
        jti: optional_string(params, "jti"),
        jtis: optional_list(params, "jtis"),
        peer: optional_any(params, ["peer", "peerDid"]),
        revoke_registration: optional_boolean(params, "revokeRegistration")
      }

      case Space.notify_credentials_revoked(actor(conn), attrs) do
        {:ok, result} -> json(conn, encode(result))
        {:error, reason} -> space_error(conn, reason)
      end
    else
      :error -> invalid_request(conn, "space is required")
    end
  end

  defp actor(conn) do
    did = Map.get(conn.assigns, :did)
    auth_kind = Map.get(conn.assigns, :auth_kind)

    if is_nil(did) and is_nil(auth_kind) do
      nil
    else
      %{
        did: did,
        grants: Map.get(conn.assigns, :grants),
        client_id: Map.get(conn.assigns, :client_id),
        auth_kind: auth_kind,
        delegation: Map.get(conn.assigns, :space_delegation),
        credential: Map.get(conn.assigns, :space_credential)
      }
    end
  end

  defp space_error(conn, reason) do
    case challenge(reason) do
      nil ->
        Xrpc.error(conn, reason)

      challenge ->
        conn
        |> put_resp_header("www-authenticate", challenge)
        |> Xrpc.error(reason)
    end
  end

  defp challenge(reason) do
    Errors.to_challenge(reason)
  rescue
    FunctionClauseError -> nil
  end

  defp invalid_request(conn, message) do
    Xrpc.error(conn, 400, "InvalidRequest", message)
  end

  defp record_response(conn, result) do
    response = %{
      "uri" => field(result, :uri),
      "cid" => field(result, :cid)
    }

    response =
      case validation_status(result) do
        nil -> response
        status -> Map.put(response, "validationStatus", status)
      end

    json(conn, encode(response))
  end

  defp validation_status(result) do
    Map.get(result, :validation_status) ||
      Map.get(result, "validation_status") ||
      Map.get(result, "validationStatus") ||
      Map.get(result, :validationStatus)
  end

  defp record_json(conn, result) do
    case accept_signature_header(conn) do
      nil ->
        json(conn, encode(result))

      header ->
        record = %{
          uri: field(result, :uri),
          cid: field(result, :cid),
          rev: field(result, :rev)
        }

        with {:ok, parsed} <- Mac.parse_accept_signature(header),
             {:ok, mac_headers} <- Mac.sign_record_headers(record, parsed) do
          conn
          |> put_mac_headers(mac_headers)
          |> json(encode(result))
        else
          {:error, _reason} -> space_error(conn, :invalid_space_mac)
        end
    end
  end

  defp accept_signature_header(conn) do
    case get_req_header(conn, "accept-signature") do
      [header | _] -> header
      [] -> nil
    end
  end

  defp star_requested?(conn, params) do
    params["format"] == "star" or accept_star?(conn)
  end

  defp accept_star?(conn) do
    conn
    |> get_req_header("accept")
    |> Enum.any?(fn value -> String.contains?(value, "application/vnd.dasl.star") end)
  end

  # A space archive arrives as one raw body, like a repo import. The read is
  # capped at the same size the repo import accepts, so a body over it is
  # refused while the socket is still being drained.
  defp read_import_body(conn) do
    max = Pesque.repo_import_max_bytes()

    case read_body(conn, length: max) do
      {:ok, body, conn} ->
        {:ok, body, conn}

      {:more, _partial, _conn} ->
        {:error, 413, "PayloadTooLarge", "import is larger than #{max} bytes"}

      {:error, reason} ->
        {:error, 400, "InvalidRequest", "could not read the request body: #{reason}"}
    end
  end

  defp put_mac_headers(conn, headers) when is_map(headers) do
    Enum.reduce(headers, conn, fn {name, value}, acc ->
      put_resp_header(acc, String.downcase(to_string(name)), to_string(value))
    end)
  end

  defp put_mac_headers(conn, _headers), do: conn

  defp normalize_write(write) when is_map(write) do
    case Map.fetch(write, "value") do
      {:ok, value} ->
        write
        |> Map.put("record", value)
        |> Map.delete("value")

      :error ->
        write
    end
  end

  defp normalize_write(write), do: write

  defp required(params, key) do
    case params[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> :error
    end
  end

  defp required_any(params, keys) do
    Enum.find_value(keys, :error, fn key ->
      case required(params, key) do
        {:ok, value} -> {:ok, value}
        :error -> nil
      end
    end)
  end

  defp required_map(params, key) do
    case params[key] do
      value when is_map(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp required_list(params, key) do
    case params[key] do
      value when is_list(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp required_any_list(params, keys) do
    Enum.find_value(keys, :error, fn key ->
      case required_list(params, key) do
        {:ok, value} -> {:ok, value}
        :error -> nil
      end
    end)
  end

  defp optional_string(params, key) do
    case params[key] do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp optional_any(params, keys) do
    Enum.find_value(keys, fn key -> optional_string(params, key) end)
  end

  defp optional_list(params, key) do
    case params[key] do
      value when is_list(value) -> value
      _ -> nil
    end
  end

  defp optional_boolean(params, key) do
    case params[key] do
      value when value in [true, "true"] -> true
      value when value in [false, "false"] -> false
      _ -> nil
    end
  end

  defp optional_integer(params, key) do
    case params[key] do
      nil ->
        {:ok, nil}

      "" ->
        {:ok, nil}

      value when is_integer(value) ->
        {:ok, value}

      value when is_binary(value) ->
        case Integer.parse(value) do
          {integer, ""} -> {:ok, integer}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp limit_param(params) do
    case params["limit"] do
      nil ->
        {:ok, nil}

      "" ->
        {:ok, nil}

      value when is_integer(value) and value in 1..100 ->
        {:ok, value}

      value when is_binary(value) ->
        case Integer.parse(value) do
          {limit, ""} when limit in 1..100 -> {:ok, limit}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp boolean_param(params, key) do
    case params[key] do
      "true" -> true
      "false" -> false
      true -> true
      false -> false
      _ -> false
    end
  end

  defp put_cursor(response, nil), do: response
  defp put_cursor(response, cursor), do: Map.put(response, "cursor", cursor)

  defp removed?(nil), do: false
  defp removed?(false), do: false
  defp removed?(_), do: true

  defp field(map, key) when is_atom(key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp encode(%_{} = struct), do: struct

  defp encode(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {encode_key(key), encode(value)} end)
  end

  defp encode(list) when is_list(list), do: Enum.map(list, &encode/1)

  defp encode(value) when is_atom(value) and value not in [nil, true, false] do
    Atom.to_string(value)
  end

  defp encode(value), do: value

  defp encode_key(key) when is_atom(key) do
    key
    |> Atom.to_string()
    |> Macro.underscore()
    |> camelize()
  end

  defp encode_key(key), do: key

  defp camelize(key) do
    case String.split(key, "_") do
      [head | tail] -> head <> Enum.map_join(tail, &String.capitalize/1)
      [] -> key
    end
  end
end
