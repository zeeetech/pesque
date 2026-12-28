defmodule PesqueWeb.Xrpc.IdentityController do
  @moduledoc "DID documents and handle resolution."

  use Phoenix.Controller, formats: [:json]

  plug PesqueWeb.Plugs.Auth,
       [require: {:identity, :handle}]
       when action in [
              :get_recommended_did_credentials,
              :update_handle
            ]

  plug PesqueWeb.Plugs.Auth,
       [require: {:identity, :all}]
       when action in [
              :submit_plc_operation,
              :request_plc_operation_signature,
              :sign_plc_operation
            ]

  plug PesqueWeb.Plugs.RateLimit,
       [bucket: :email_delivery, limit: 3, window: 900_000]
       when action in [:request_plc_operation_signature]

  plug PesqueWeb.Plugs.RateLimit,
       [bucket: :email_cooldown, limit: 1, window: 60_000]
       when action in [:request_plc_operation_signature]

  plug PesqueWeb.Plugs.RateLimit,
       [bucket: :write, limit: 600, window: 300_000, scope: :account]
       when action in [
              :update_handle,
              :submit_plc_operation,
              :request_plc_operation_signature,
              :sign_plc_operation
            ]

  alias Pesque.Accounts
  alias Pesque.Plc
  alias PesqueWeb.Xrpc

  # The server's own DID is always a host-level did:web, so its document is
  # always served here. It is the host identity, independent of any account's
  # method: a did:plc account's document lives at the directory, but the
  # server's own did:web document lives at this route in every mode.
  def did_document(conn, _params) do
    json(conn, Pesque.Identity.did_document())
  end

  # The HTTPS half of handle resolution. The DID answered depends on the name
  # the request arrived under, so the account is looked up by that handle and
  # its own stored DID is what comes back: a handle can be moved without its
  # DID moving, and answering with a re-derived one would resolve the handle to
  # an account that does not exist.
  #
  # Lookup is by the stored handle, so a name no row carries is a 404 rather
  # than a DID for somebody else's account.
  def atproto_did(conn, _params) do
    case did_for_host(conn.host) do
      {:ok, did} ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(200, did)

      {:error, _reason} ->
        send_resp(conn, 404, "")
    end
  end

  def user_did_document(conn, %{"username" => username}) do
    case Accounts.did_document_for(username) do
      {:ok, doc} -> json(conn, doc)
      {:error, _reason} -> send_resp(conn, 404, "")
    end
  end

  def resolve_handle(conn, %{"handle" => handle}) do
    case Accounts.resolve_handle(handle) do
      {:ok, did} ->
        json(conn, %{"did" => did})

      {:error, _reason} ->
        Xrpc.error(conn, 400, "HandleNotFound", "no such handle on this server")
    end
  end

  def resolve_handle(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "missing required param: handle")
  end

  # The frame is the point of this endpoint: a handle change is only useful to
  # anyone whose identity cache is stale, and that cache is what the firehose
  # feeds. Accounts.update_handle/2 emits it once the row is written, so an
  # #identity frame never announces a handle this server does not resolve.
  def update_handle(conn, %{"handle" => handle}) do
    case Accounts.update_handle(conn.assigns.current_user, handle) do
      {:ok, _user} -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def update_handle(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "missing required param: handle")
  end

  # What a client puts in the DID document it asks the old PDS to sign. The
  # account's own key and handle are answered from the row, not from the
  # request, so the recommendation always names this server.
  def get_recommended_did_credentials(conn, _params) do
    case Plc.recommended_credentials(conn.assigns.current_user) do
      {:ok, credentials} -> json(conn, credentials)
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  # The operation is signed by the old PDS and arrives already signed; this
  # server's job is to refuse one that would leave the identity unusable from
  # here, then pass it on. A refusal happens before the directory sees it.
  def submit_plc_operation(conn, %{"operation" => operation}) do
    case Plc.submit_operation(conn.assigns.current_user, operation) do
      {:ok, _did} -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  def submit_plc_operation(conn, _params) do
    Xrpc.error(conn, 400, "InvalidRequest", "missing required param: operation")
  end

  # Configured delivery carries the code to the account holder or operator;
  # it is also mintable through `pesque account token --purpose plc`.
  # Unlike the deletion token it is not answered in
  # the body, since nothing on the server waits on it and the operator reads it
  # where they already work. The lexicon declares no output, so the answer is
  # the empty object.
  def request_plc_operation_signature(conn, _params) do
    case Plc.request_operation_signature(conn.assigns.current_user) do
      {:ok, _issued} -> json(conn, %{})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  # The signature is the whole point of this endpoint: the account is moving
  # out, so the operation it signs names whatever host it is moving to, and
  # the only thing this server checks before signing is that the request is a
  # well-shaped patch over the stored operation, paid for with the code
  # requestPlcOperationSignature issued.
  def sign_plc_operation(conn, params) do
    case Plc.sign_operation(conn.assigns.current_user, params) do
      {:ok, operation} -> json(conn, %{"operation" => operation})
      {:error, reason} -> Xrpc.error(conn, reason)
    end
  end

  # The server's own names answer with the server's own DID, which is not the
  # same question as an account's handle: it is the host-level identity the
  # /.well-known/did.json beside this endpoint publishes. In single mode the
  # handle may belong to a separate did:plc account, so resolve the account
  # first when this host is its handle domain.
  defp did_for_host(host) do
    host = strip_port(host)
    handle_domain = strip_port(Pesque.handle_domain())
    hostname = strip_port(Pesque.hostname())

    account_result =
      if Pesque.mode() == :single and host == handle_domain do
        Accounts.resolve_handle(host)
      else
        {:error, :not_found}
      end

    case account_result do
      {:ok, _did} = found -> found
      {:error, _reason} when host == hostname -> {:ok, Pesque.Identity.did()}
      {:error, _reason} -> Accounts.resolve_handle(host)
    end
  end

  defp strip_port(host) do
    host |> String.split(":", parts: 2) |> hd() |> String.downcase()
  end
end
