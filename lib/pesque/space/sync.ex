defmodule Pesque.Space.Sync do
  @moduledoc """
  Federated synchronization, delegation, credentials, repository export, and
  notification handling for ATProto Spaces.

  This module owns the Phase 3 domain logic while reusing the Phase 2
  authorization helpers in `Pesque.Space`. It never touches public repository
  tables: all persistence goes through `Pesque.Space.Store`.
  """

  alias Pesque.CBOR
  alias Pesque.CID
  alias Pesque.Car
  alias Pesque.Crypto.P256
  alias Pesque.Space
  alias Pesque.Space.{Mac, Notifier, Policy, Store, Tokens, Uri}

  @type actor :: %{required(:did) => String.t(), optional(atom()) => term()}
  @type params :: map()
  @type error :: {:error, term()}

  @doc """
  Issues an `atproto-space-delegation+jwt` for a space the actor may read.
  """
  @spec get_delegation_token(actor() | nil, params(), keyword()) ::
          {:ok, %{token: String.t()}} | error()
  def get_delegation_token(actor, params, opts \\ []) do
    aud = blank_to_nil(param(params, [:aud, "aud"]))

    with {:ok, ref} <- parse_space_ref(params),
         :ok <- Space.ensure_active_host(ref.space_did),
         true <- is_binary(aud),
         {:ok, role} <- delegation_role(actor, ref),
         {:ok, jwt} <-
           Tokens.issue_delegation(
             ref.space_did,
             Uri.format_space(ref),
             aud,
             token_opts(params, role, opts)
           ) do
      {:ok, %{token: jwt}}
    else
      false -> {:error, :invalid_request}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Authorizes a peer for federated space sync and issues a sync credential.
  """
  @spec authorize_space_sync(actor() | nil, params(), keyword()) ::
          {:ok, map()} | error()
  def authorize_space_sync(actor, params, opts \\ []) do
    with {:ok, ref} <- parse_space_ref(params),
         :ok <- Space.ensure_active_host(ref.space_did),
         {:ok, _space} <- fetch_active_space(ref),
         {:ok, peer_did} <- authorize_sync_peer(actor, params, ref, opts),
         {:ok, kem_pub, cnf_kid} <- resolve_peer_kem(peer_did, params, opts),
         {:ok, derived} <- Mac.derive_sender_key(kem_pub, opts),
         {:ok, issued} <- issue_credential(ref, cnf_kid, peer_did, derived, params, opts) do
      expires_at_iso = issued.exp |> DateTime.from_unix!() |> DateTime.to_iso8601()

      {:ok, _credential} =
        Store.put_sync_credential(%{
          id: issued.jti,
          space: ref,
          peer_did: peer_did,
          direction: "inbound",
          hpke_enc: derived.enc_compressed,
          mac_key: derived.mac_key,
          expires_at: expires_at_iso
        })

      space_uri = Uri.format_space(ref)
      space_rev = Store.get_space_rev(ref)

      notify_endpoint =
        blank_to_nil(param(params, [:notify_endpoint, :notifyEndpoint, "notifyEndpoint"]))

      if http_endpoint?(notify_endpoint) do
        {:ok, _registration} = Store.upsert_registration(ref, peer_did, notify_endpoint)

        {:ok, _notification} =
          Store.enqueue_notification(notify_endpoint, "confirmRegistration", %{
            "space" => space_uri,
            "syncer" => peer_did,
            "spaceRev" => space_rev
          })

        Notifier.notify_now()
      end

      {:ok,
       %{
         credential: issued.token,
         jti: issued.jti,
         expires_at: expires_at_iso,
         enc: Base.url_encode64(derived.enc_compressed, padding: false),
         enc_did_key: derived.enc_did_key,
         space_rev: space_rev
       }}
    end
  end

  @doc """
  Lists the writers of a space the actor may read.
  """
  @spec list_writers(actor() | nil, params(), keyword()) ::
          {:ok, %{writers: [map()], cursor: String.t() | nil}} | error()
  def list_writers(actor, params, _opts \\ []) do
    with {:ok, ref} <- parse_space_ref(params),
         :ok <- authorize_read(actor, ref),
         {:ok, result} <-
           Store.list_writers(ref,
             cursor: param(params, [:cursor, "cursor"]),
             limit: param(params, [:limit, "limit"])
           ) do
      writers =
        Enum.map(result.writers, fn writer ->
          %{
            repo: writer.writer_did,
            rev: writer.rev,
            space_rev: writer.space_rev,
            commit_cid: writer.commit_cid,
            removed_at: writer.removed_at,
            updated_at: writer.updated_at
          }
        end)

      {:ok, %{writers: writers, cursor: result.cursor}}
    end
  end

  @doc """
  Returns the latest commit known for a writer in a space.
  """
  @spec get_latest_commit(actor() | nil, params(), keyword()) ::
          {:ok, map(), map()} | error()
  def get_latest_commit(actor, params, opts \\ []) do
    with {:ok, ref} <- parse_space_ref(params),
         :ok <- authorize_read(actor, ref),
         {:ok, repo} <- required_did(params, [:repo, "repo"]),
         {:ok, writer} <- active_writer(ref, repo) do
      payload = %{
        cid: writer.commit_cid,
        rev: writer.rev,
        space_rev: writer.space_rev,
        repo: writer.writer_did,
        space: Uri.format_space(ref)
      }

      with {:ok, mac_headers} <- maybe_sign_commit(payload, opts) do
        {:ok, payload, mac_headers}
      end
    end
  end

  @doc """
  Exports a writer's space repository as a CAR v1 binary.
  """
  @spec get_repo(actor() | nil, params(), keyword()) ::
          {:ok, map(), map()} | error()
  def get_repo(actor, params, opts \\ []) do
    with {:ok, ref} <- parse_space_ref(params),
         :ok <- authorize_read(actor, ref),
         {:ok, repo} <- required_did(params, [:repo, "repo"]),
         {:ok, writer} <- active_writer(ref, repo),
         {:ok, records} <-
           Store.list_writer_records(ref, repo, since: param(params, [:since, "since"])) do
      commit_cid = CID.parse(writer.commit_cid)

      blocks =
        Enum.reduce(records, %{commit_cid => writer.commit_cbor}, fn record, acc ->
          Map.put(acc, CID.parse(record.cid), record.value_cbor)
        end)

      car = Car.encode([commit_cid], blocks)

      payload = %{
        car: car,
        cid: writer.commit_cid,
        rev: writer.rev,
        space_rev: writer.space_rev,
        repo: writer.writer_did,
        space: Uri.format_space(ref)
      }

      with {:ok, mac_headers} <- maybe_sign_commit(payload, opts) do
        {:ok, payload, mac_headers}
      end
    end
  end

  @doc """
  Lists a writer's operation log in a space.
  """
  @spec list_repo_ops(actor() | nil, params(), keyword()) ::
          {:ok, %{ops: [map()], cursor: String.t() | nil}} | error()
  def list_repo_ops(actor, params, _opts \\ []) do
    with {:ok, ref} <- parse_space_ref(params),
         :ok <- authorize_read(actor, ref),
         {:ok, repo} <- required_did(params, [:repo, "repo"]),
         {:ok, result} <-
           Store.list_ops(ref, repo,
             since: param(params, [:since, "since"]),
             cursor: param(params, [:cursor, "cursor"]),
             limit: param(params, [:limit, "limit"])
           ) do
      ops = Enum.map(result.ops, &format_op/1)
      {:ok, %{ops: ops, cursor: result.cursor}}
    end
  end

  @doc """
  Records a repository update reported by a peer and notifies confirmed syncers.
  """
  @spec notify_repo_update(actor() | nil | :internal, params(), keyword()) ::
          {:ok, %{space_rev: String.t() | nil, updated: boolean()}} | error()
  def notify_repo_update(actor, params, _opts \\ []) do
    with {:ok, ref} <- parse_space_ref(params),
         :ok <- Space.ensure_active_host(ref.space_did),
         {:ok, space} <- fetch_active_space(ref),
         {:ok, repo} <- required_did(params, [:repo, "repo"]),
         :ok <- authorize_notification(actor, ref, [repo, ref.space_did]),
         :ok <- authorize_remote_write(space, ref, repo),
         {:ok, rev} <- required_binary(params, [:rev, "rev"]),
         {:ok, commit_cid} <-
           required_binary(params, [:commit_cid, :commitCid, "commitCid", "commit_cid"]),
         {:ok, result} <-
           Store.upsert_remote_writer(
             ref,
             repo,
             rev,
             commit_cid,
             decode_commit_cbor(
               param(params, [:commit_cbor, :commitCbor, "commitCbor", "commit_cbor"])
             )
           ) do
      if result.updated do
        enqueue_repo_update_notifications(ref, repo, rev, result.space_rev)
      end

      {:ok, %{space_rev: result.space_rev, updated: result.updated}}
    end
  end

  @doc """
  Acknowledges a space revision reported by a syncer.
  """
  @spec notify_space_update(actor() | nil | :internal, params(), keyword()) ::
          {:ok, %{acknowledged: true}} | error()
  def notify_space_update(actor, params, _opts \\ []) do
    with {:ok, ref} <- parse_space_ref(params),
         :ok <- authorize_notification(actor, ref, [ref.space_did]),
         :ok <- maybe_update_registration_rev(ref, params) do
      {:ok, %{acknowledged: true}}
    end
  end

  @doc """
  Confirms a syncer registration for a space.
  """
  @spec confirm_registration(actor() | nil | :internal, params(), keyword()) ::
          {:ok, %{confirmed: true, confirmed_at: String.t() | nil}} | error()
  def confirm_registration(actor, params, _opts \\ []) do
    syncer =
      param(params, [:syncer, "syncer"]) ||
        case actor do
          %{did: did} -> did
          _other -> nil
        end

    with {:ok, ref} <- parse_space_ref(params),
         {:ok, syncer} <- required_did_value(syncer, [:syncer, "syncer"]),
         :ok <- authorize_notification(actor, ref, [ref.space_did, syncer]),
         {:ok, registration} <- confirm_store_registration(ref, syncer) do
      {:ok, %{confirmed: true, confirmed_at: registration.confirmed_at}}
    end
  end

  @doc """
  Revokes sync credentials and optionally a peer registration.
  """
  @spec notify_credentials_revoked(actor() | nil | :internal, params(), keyword()) ::
          {:ok, %{revoked: non_neg_integer()}} | error()
  def notify_credentials_revoked(actor, params, _opts \\ []) do
    with {:ok, ref} <- parse_space_ref(params),
         :ok <- authorize_notification(actor, ref, [ref.space_did]),
         {:ok, jtis} <- requested_jtis(params),
         {:ok, peer} <- optional_peer(params),
         :ok <- require_revocation_target(jtis, peer) do
      Enum.each(jtis, &Store.revoke_sync_credential(ref, &1))

      peer_revoked =
        if is_binary(peer) do
          peer_jtis = Store.revoke_peer_credentials(ref, peer)

          if param(
               params,
               [
                 :revoke_registration,
                 :revokeRegistration,
                 "revokeRegistration",
                 "revoke_registration"
               ],
               false
             ) ==
               true do
            Store.delete_registration(ref, peer)
          end

          length(peer_jtis)
        else
          0
        end

      {:ok, %{revoked: length(jtis) + peer_revoked}}
    end
  end

  @doc """
  Handles a local notification payload produced by the notifier.
  """
  @spec handle_local_notification(atom(), map() | String.t()) :: {:ok, term()} | error()
  def handle_local_notification(kind, payload) do
    params = normalize_notification(payload)

    case kind do
      :notify_repo_update -> notify_repo_update(:internal, params)
      :notify_space_update -> notify_space_update(:internal, params)
      :confirm_registration -> confirm_registration(:internal, params)
      :notify_credentials_revoked -> notify_credentials_revoked(:internal, params)
      other -> {:error, {:unknown_notification, other}}
    end
  end

  @doc """
  Enqueues `notifySpaceUpdate` to every confirmed registration for a space.
  """
  @spec enqueue_space_update_notifications(Uri.t(), String.t() | nil, keyword()) :: :ok
  def enqueue_space_update_notifications(%Uri{} = ref, space_rev, opts \\ []) do
    exclude_did = Keyword.get(opts, :exclude_did)
    repo = Keyword.get(opts, :repo)
    rev = Keyword.get(opts, :rev)

    payload =
      %{"space" => Uri.format_space(ref), "spaceRev" => space_rev}
      |> maybe_put_payload("repo", repo)
      |> maybe_put_payload("rev", rev)

    ref
    |> Store.list_registrations(confirmed_only: true)
    |> Enum.reject(fn registration -> registration.syncer_did == exclude_did end)
    |> Enum.each(fn registration ->
      {:ok, _notification} =
        Store.enqueue_notification(
          registration.notify_endpoint,
          "notifySpaceUpdate",
          payload
        )
    end)

    Notifier.notify_now()
    :ok
  end

  @doc """
  Revokes every active credential for each peer and notifies confirmed
  registrations whose credentials were actually revoked.
  """
  @spec revoke_and_notify_peers(Uri.t(), [String.t()]) :: :ok
  def revoke_and_notify_peers(%Uri{} = ref, peer_dids) when is_list(peer_dids) do
    enqueued? =
      peer_dids
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.reduce(false, fn peer_did, enqueued? ->
        case Store.revoke_peer_credentials(ref, peer_did) do
          [] ->
            enqueued?

          jtis ->
            case Store.get_registration(ref, peer_did) do
              {:ok, registration} ->
                {:ok, _notification} =
                  Store.enqueue_notification(
                    registration.notify_endpoint,
                    "notifyCredentialsRevoked",
                    %{
                      "space" => Uri.format_space(ref),
                      "peer" => peer_did,
                      "jtis" => jtis
                    }
                  )

                true

              {:error, :not_found} ->
                enqueued?
            end
        end
      end)

    if enqueued?, do: Notifier.notify_now()
    :ok
  end

  # ---------------------------------------------------------------------------
  # Authorization
  # ---------------------------------------------------------------------------

  defp delegation_role(actor, ref) do
    if actor_did(actor) == ref.space_did do
      with :ok <- Space.check_read_scope(actor, ref),
           {:ok, _space} <- fetch_active_space(ref) do
        {:ok, "admin"}
      end
    else
      if is_map(actor) do
        with :ok <- Space.authorize_read_space(actor, ref),
             :ok <- Space.check_read_scope(actor, ref),
             {:ok, space} <- fetch_active_space(ref) do
          role =
            case Policy.authorize_write(
                   space.policy,
                   ref.space_did,
                   actor_did(actor),
                   member_lookup: &Store.get_member(ref, &1),
                   space_uri: Uri.format_space(ref)
                 ) do
              :ok -> "write"
              {:error, _reason} -> "read"
            end

          {:ok, role}
        end
      else
        {:error, :space_not_found}
      end
    end
  end

  defp token_opts(params, default_role, opts) do
    role = blank_to_nil(param(params, [:role, "role"])) || default_role
    scope = blank_to_nil(param(params, [:scope, "scope"]))
    ttl = param(params, [:ttl, "ttl"])

    opts
    |> Keyword.put(:role, role)
    |> maybe_put_opt(:scope, scope)
    |> maybe_put_opt(:ttl, if(is_integer(ttl) and ttl > 0, do: ttl))
  end

  defp authorize_read(actor, ref) do
    if is_map(actor) do
      with :ok <- Space.authorize_read_space(actor, ref) do
        Space.check_read_scope(actor, ref)
      end
    else
      {:error, :space_not_found}
    end
  end

  defp authorize_notification(:internal, _ref, _dids), do: :ok

  defp authorize_notification(actor, ref, dids) do
    if authorized_notification_actor?(actor, ref, dids) do
      :ok
    else
      {:error, :invalid_delegation_token}
    end
  end

  defp authorized_notification_actor?(actor, ref, dids) when is_map(actor) do
    case Map.get(actor, :auth_kind) do
      kind when kind in [:space_credential, :space_delegation] ->
        same_space?(actor_space_ref(actor), ref)

      _other ->
        did = Map.get(actor, :did)
        is_binary(did) and did in dids
    end
  end

  defp authorized_notification_actor?(_actor, _ref, _dids), do: false

  defp authorize_sync_peer(actor, params, ref, opts) do
    delegation_token =
      blank_to_nil(param(params, [:delegation_token, :delegationToken, "delegationToken"]))

    cond do
      is_binary(delegation_token) ->
        with {:ok, verified} <-
               Tokens.verify_delegation(
                 delegation_token,
                 Tokens.space_host_aud(ref.space_did),
                 opts
               ),
             :ok <- ensure_same_space(verified.space_ref, ref) do
          sync_peer_did(params, actor)
        end

      actor_auth_kind(actor) == :space_delegation ->
        with {:ok, delegation} <- actor_delegation(actor),
             :ok <- ensure_same_space(delegation.space_ref, ref) do
          sync_peer_did(params, actor)
        end

      actor_auth_kind(actor) == :oauth ->
        with :ok <- Space.authorize_read_space(actor, ref),
             :ok <- Space.check_read_scope(actor, ref) do
          sync_peer_did(params, actor)
        end

      true ->
        {:error, :invalid_delegation_token}
    end
  end

  defp actor_delegation(%{delegation: %{space_ref: %Uri{}} = delegation}), do: {:ok, delegation}
  defp actor_delegation(_actor), do: {:error, :invalid_delegation_token}

  defp sync_peer_did(params, actor) do
    candidate =
      first_present(params, [
        :syncer,
        "syncer",
        :peer,
        "peer",
        :peer_did,
        :peerDid,
        "peerDid",
        "peer_did"
      ]) || actor_did(actor)

    required_did_value(candidate, [:syncer, "syncer"])
  end

  defp actor_auth_kind(%{auth_kind: kind}), do: kind
  defp actor_auth_kind(_actor), do: nil

  defp actor_did(%{did: did}) when is_binary(did), do: did
  defp actor_did(_actor), do: nil

  defp actor_space_ref(%{delegation: %{space_ref: %Uri{} = ref}}), do: ref
  defp actor_space_ref(%{credential: %{space_ref: %Uri{} = ref}}), do: ref
  defp actor_space_ref(%{space_ref: %Uri{} = ref}), do: ref
  defp actor_space_ref(_actor), do: nil

  defp same_space?(%Uri{} = left, %Uri{} = right) do
    left.space_did == right.space_did and left.space_type == right.space_type and
      left.skey == right.skey
  end

  defp same_space?(_left, _right), do: false

  defp ensure_same_space(space_ref, ref) do
    if same_space?(space_ref, ref), do: :ok, else: {:error, :bad_space_audience}
  end

  defp authorize_remote_write(space, ref, repo) do
    Policy.authorize_write(
      space.policy,
      ref.space_did,
      repo,
      member_lookup: &Store.get_member(ref, &1),
      space_uri: Uri.format_space(ref)
    )
  end

  # ---------------------------------------------------------------------------
  # Credentials & MACs
  # ---------------------------------------------------------------------------

  defp resolve_peer_kem(peer_did, params, opts) do
    cnf_kid =
      blank_to_nil(param(params, [:cnf_kid, :cnfKid, "cnfKid", "cnf_kid"]))

    case Tokens.resolve_kem_key(peer_did, opts) do
      {:ok, kem_pub} when is_binary(kem_pub) ->
        {:ok, kem_pub, cnf_kid || P256.did_key(kem_pub)}

      _error ->
        with true <- is_binary(cnf_kid),
             {:ok, kem_pub} <- P256.from_did_key(cnf_kid) do
          {:ok, kem_pub, cnf_kid}
        else
          _other -> {:error, :invalid_credential}
        end
    end
  end

  defp issue_credential(ref, cnf_kid, peer_did, derived, params, opts) do
    ttl = param(params, [:ttl, "ttl"])

    token_opts =
      [
        cnf_kid: cnf_kid,
        peer_did: peer_did,
        hpke_enc: derived.enc_compressed,
        aud: peer_did
      ] ++ ttl_opts(ttl) ++ opts

    Tokens.issue_credential(ref.space_did, Uri.format_space(ref), token_opts)
  end

  defp ttl_opts(ttl) when is_integer(ttl) and ttl > 0, do: [ttl: ttl]
  defp ttl_opts(_ttl), do: []

  defp maybe_sign_commit(payload, opts) do
    case blank_to_nil(Keyword.get(opts, :accept_signature)) do
      nil ->
        {:ok, %{}}

      accept_signature ->
        with {:ok, parsed} <- Mac.parse_accept_signature(accept_signature),
             {:ok, headers} <- Mac.sign_commit_headers(payload, parsed, opts) do
          {:ok, headers}
        else
          {:error, _reason} -> {:error, :invalid_space_mac}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Notifications
  # ---------------------------------------------------------------------------

  defp enqueue_repo_update_notifications(ref, repo, rev, space_rev) do
    payload =
      %{"space" => Uri.format_space(ref), "spaceRev" => space_rev, "repo" => repo, "rev" => rev}

    ref
    |> Store.list_registrations(confirmed_only: true)
    |> Enum.reject(fn registration -> registration.syncer_did == repo end)
    |> Enum.each(fn registration ->
      {:ok, _notification} =
        Store.enqueue_notification(
          registration.notify_endpoint,
          "notifySpaceUpdate",
          payload
        )
    end)

    Notifier.notify_now()
    :ok
  end

  defp maybe_update_registration_rev(ref, params) do
    space_rev = param(params, [:space_rev, :spaceRev, "spaceRev", "space_rev"])
    syncer = blank_to_nil(param(params, [:syncer, "syncer"]))

    if is_binary(space_rev) do
      if is_binary(syncer) do
        Store.update_registration_space_rev(ref, syncer, space_rev)
      else
        ref
        |> Store.list_registrations()
        |> Enum.each(fn registration ->
          Store.update_registration_space_rev(ref, registration.syncer_did, space_rev)
        end)
      end
    end

    :ok
  end

  defp confirm_store_registration(ref, syncer) do
    case Store.confirm_registration(ref, syncer) do
      {:ok, registration} -> {:ok, registration}
      {:error, :not_found} -> {:error, :registration_not_confirmed}
    end
  end

  defp requested_jtis(params) do
    jti = blank_to_nil(param(params, [:jti, "jti"]))
    jtis = param(params, [:jtis, "jtis"])

    jtis =
      case jtis do
        list when is_list(list) -> Enum.filter(list, &(is_binary(&1) and &1 != ""))
        _other -> []
      end

    {:ok, if(is_binary(jti), do: [jti | jtis], else: jtis)}
  end

  defp optional_peer(params) do
    peer =
      blank_to_nil(param(params, [:peer, :peer_did, :peerDid, "peerDid", "peer_did", "peer"]))

    case peer do
      nil -> {:ok, nil}
      did -> required_did_value(did, [:peer, "peer"])
    end
  end

  defp require_revocation_target(jtis, peer) do
    if jtis != [] or is_binary(peer) do
      :ok
    else
      {:error, {:invalid_request, "jti or peer is required"}}
    end
  end

  defp normalize_notification(payload) when is_binary(payload) do
    case JSON.decode(payload) do
      {:ok, decoded} when is_map(decoded) -> normalize_notification(decoded)
      _other -> %{}
    end
  end

  defp normalize_notification(payload) when is_map(payload) do
    %{
      space: param(payload, [:space, "space"]),
      repo: param(payload, [:repo, "repo"]),
      rev: param(payload, [:rev, "rev"]),
      commit_cid: param(payload, [:commit_cid, :commitCid, "commitCid", "commit_cid"]),
      commit_cbor: param(payload, [:commit_cbor, :commitCbor, "commitCbor", "commit_cbor"]),
      space_rev: param(payload, [:space_rev, :spaceRev, "spaceRev", "space_rev"]),
      syncer: param(payload, [:syncer, "syncer"]),
      jti: param(payload, [:jti, "jti"]),
      jtis: param(payload, [:jtis, "jtis"]),
      peer: param(payload, [:peer, :peer_did, :peerDid, "peerDid", "peer_did", "peer"]),
      revoke_registration:
        param(
          payload,
          [
            :revoke_registration,
            :revokeRegistration,
            "revokeRegistration",
            "revoke_registration"
          ],
          false
        ) == true
    }
  end

  defp normalize_notification(_payload), do: %{}

  # ---------------------------------------------------------------------------
  # Shared helpers
  # ---------------------------------------------------------------------------

  defp parse_space_ref(params) do
    params
    |> param([:space, "space"])
    |> Uri.parse_space()
  end

  defp fetch_active_space(ref) do
    case Store.get_active_space(ref) do
      {:ok, space} -> {:ok, space}
      {:error, _reason} -> {:error, :space_not_found}
    end
  end

  defp active_writer(ref, repo) do
    case Store.get_writer(ref, repo) do
      nil -> {:error, :space_record_not_found}
      %{removed_at: removed_at} when not is_nil(removed_at) -> {:error, :space_record_not_found}
      writer -> {:ok, writer}
    end
  end

  defp required_did(params, keys) do
    params
    |> param(keys)
    |> required_did_value(keys)
  end

  defp required_did_value(value, _keys) when is_binary(value) do
    if Uri.valid_did?(value) do
      {:ok, value}
    else
      {:error, :invalid_did}
    end
  end

  defp required_did_value(_value, [:syncer, "syncer"]) do
    {:error, {:invalid_request, "syncer is required"}}
  end

  defp required_did_value(_value, _keys), do: {:error, :invalid_did}

  defp required_binary(params, keys) do
    case blank_to_nil(param(params, keys)) do
      value when is_binary(value) -> {:ok, value}
      _other -> {:error, :invalid_request}
    end
  end

  defp format_op(op) do
    %{
      seq: op.seq,
      repo: op.writer_did,
      writer_did: op.writer_did,
      rev: op.rev,
      idx: op.idx,
      action: op.action,
      collection: op.collection,
      rkey: op.rkey,
      cid: op.cid,
      value: decode_record_cbor(op.record_cbor),
      created_at: op.created_at
    }
  end

  defp decode_record_cbor(nil), do: nil

  defp decode_record_cbor(binary) when is_binary(binary) do
    {value, _rest} = CBOR.decode(binary)
    value
  end

  defp decode_commit_cbor(nil), do: nil

  defp decode_commit_cbor(binary) when is_binary(binary) do
    cond do
      valid_cbor?(binary) ->
        binary

      String.printable?(binary) ->
        case decode_base64(binary) do
          {:ok, decoded} -> decoded
          :error -> binary
        end

      true ->
        binary
    end
  end

  defp decode_commit_cbor(_value), do: nil

  defp decode_base64(value) do
    with :error <- Base.url_decode64(value, padding: false),
         :error <- Base.url_decode64(value),
         :error <- Base.decode64(value) do
      :error
    else
      {:ok, decoded} -> {:ok, decoded}
    end
  end

  defp valid_cbor?(binary) do
    {_term, <<>>} = CBOR.decode(binary)
    true
  rescue
    _error -> false
  end

  defp http_endpoint?(value) when is_binary(value) and value != "" do
    case URI.parse(value) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        true

      _other ->
        false
    end
  end

  defp http_endpoint?(_value), do: false

  defp param(params, keys, default \\ nil)

  defp param(params, keys, default) when is_map(params) do
    first_present(params, keys) || default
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

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp maybe_put_payload(payload, _key, nil), do: payload
  defp maybe_put_payload(payload, key, value), do: Map.put(payload, key, value)
end
