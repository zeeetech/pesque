defmodule Pesque.Space.Notifier do
  @moduledoc """
  Supervised OTP worker that drains outbound ATProto Space notifications from
  `space_notifications` with exponential backoff, jitter, and local-PDS
  short-circuiting.

  Delivery policies follow RFC 0016:

    * `notifyRepoUpdate` — exponential backoff starting at 60s, capped at 1h,
      dropped after 24h.
    * `notifySpaceUpdate`, `notifyCredentialsRevoked`, `confirmRegistration` —
      stepped backoff `[60s, 10m, 1h, 6h, 12h]`, dropped after 72h.

  When `target_pds` is `"local"` or matches the local PDS origin, delivery
  short-circuits directly to the local handler without an HTTP roundtrip.
  """

  use GenServer

  alias Pesque.Space.Store

  require Logger

  @default_interval_ms 5_000
  @default_batch_size 25
  @repo_update_max_age_secs 24 * 3_600
  @critical_max_age_secs 72 * 3_600
  @critical_schedule [60, 600, 3_600, 21_600, 43_200]

  @endpoint_nsids %{
    "notifyRepoUpdate" => "com.atproto.space.notifyRepoUpdate",
    "notifySpaceUpdate" => "com.atproto.space.notifySpaceUpdate",
    "confirmRegistration" => "com.atproto.space.confirmRegistration",
    "notifyCredentialsRevoked" => "com.atproto.space.notifyCredentialsRevoked"
  }

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Triggers an immediate asynchronous drain pass if the notifier process is running.
  """
  @spec notify_now() :: :ok
  def notify_now do
    if Process.whereis(__MODULE__) do
      send(__MODULE__, :drain)
    end

    :ok
  end

  @doc """
  Synchronously drains up to `:limit` due notifications and returns a summary map.
  Intended for deterministic testing and maintenance tasks.

  Options:
    * `:now` — `%DateTime{}` (default `DateTime.utc_now/0`)
    * `:limit` — batch size (default #{@default_batch_size})
    * `:http_client` — module implementing `request/5` (default app env `:space_http_client` or `Pesque.HTTP`)
    * `:local_dispatcher` — 2-arity function `(endpoint, payload) -> :ok | {:ok, term()} | {:error, term()}`
    * `:jitter` — boolean, default `true` (set `false` in tests for deterministic backoff)
  """
  @spec drain_once(keyword()) :: %{
          delivered: non_neg_integer(),
          rescheduled: non_neg_integer(),
          dropped: non_neg_integer()
        }
  def drain_once(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    limit = Keyword.get(opts, :limit, @default_batch_size)
    now_iso = DateTime.to_iso8601(now)

    Store.due_notifications(now_iso, limit)
    |> Enum.reduce(%{delivered: 0, rescheduled: 0, dropped: 0}, fn item, acc ->
      case deliver_one(item, now, opts) do
        :delivered -> Map.update!(acc, :delivered, &(&1 + 1))
        :rescheduled -> Map.update!(acc, :rescheduled, &(&1 + 1))
        :dropped -> Map.update!(acc, :dropped, &(&1 + 1))
      end
    end)
  end

  @doc """
  Computes the next retry delay in seconds for an endpoint and attempt count
  (1-indexed: first failure is `attempt = 1`).
  """
  @spec backoff_seconds(String.t(), pos_integer(), boolean()) :: pos_integer()
  def backoff_seconds(endpoint, attempt, jitter \\ true)
      when is_binary(endpoint) and is_integer(attempt) and attempt >= 1 do
    base =
      case endpoint do
        "notifyRepoUpdate" ->
          min(60 * trunc(:math.pow(2, attempt - 1)), 3_600)

        _critical ->
          idx = min(attempt - 1, length(@critical_schedule) - 1)
          Enum.at(@critical_schedule, idx)
      end

    if jitter do
      spread = max(div(base, 5), 1)
      delta = :rand.uniform(spread * 2 + 1) - spread - 1
      max(1, base + delta)
    else
      base
    end
  end

  @doc """
  Returns the maximum retention window in seconds for the given notification endpoint.
  """
  @spec max_age_seconds(String.t()) :: pos_integer()
  def max_age_seconds("notifyRepoUpdate"), do: @repo_update_max_age_secs
  def max_age_seconds(_endpoint), do: @critical_max_age_secs

  # ---------------------------------------------------------------------------
  # GenServer callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)
    schedule_tick(interval)
    {:ok, %{interval_ms: interval, opts: opts}}
  end

  @impl true
  def handle_info(:drain, state) do
    run_async_drain(state.opts)
    {:noreply, state}
  end

  def handle_info(:tick, state) do
    run_async_drain(state.opts)
    schedule_tick(state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule_tick(interval_ms) do
    Process.send_after(self(), :tick, interval_ms)
  end

  defp run_async_drain(opts) do
    if Process.whereis(Pesque.TaskSupervisor) do
      Task.Supervisor.start_child(Pesque.TaskSupervisor, fn ->
        try do
          drain_once(opts)
        rescue
          error ->
            Logger.warning("space notifier drain failed: #{Exception.message(error)}")
        end
      end)
    else
      drain_once(opts)
    end
  end

  # ---------------------------------------------------------------------------
  # Delivery logic
  # ---------------------------------------------------------------------------

  defp deliver_one(item, now, opts) do
    if expired?(item, now) do
      Store.delete_notification(item.id)
      :dropped
    else
      case dispatch(item, opts) do
        :ok ->
          Store.mark_notification_delivered(item.id)
          :delivered

        {:permanent_error, reason} ->
          Logger.warning("space notification dropped permanently",
            id: item.id,
            endpoint: item.endpoint,
            reason: inspect(reason)
          )

          Store.delete_notification(item.id)
          :dropped

        {:retryable_error, reason} ->
          next_attempt = item.attempts + 1
          jitter = Keyword.get(opts, :jitter, true)
          delay = backoff_seconds(item.endpoint, next_attempt, jitter)
          next_at = now |> DateTime.add(delay, :second) |> DateTime.to_iso8601()
          Store.reschedule_notification(item.id, next_attempt, next_at, format_reason(reason))
          :rescheduled
      end
    end
  end

  defp dispatch(item, opts) do
    if local_target?(item.target_pds) do
      dispatch_local(item, opts)
    else
      dispatch_http(item, opts)
    end
  end

  defp dispatch_local(item, opts) do
    dispatcher =
      Keyword.get(opts, :local_dispatcher) ||
        Application.get_env(:pesque, :space_local_dispatcher, &default_local_dispatch/2)

    try do
      case dispatcher.(item.endpoint, item.payload) do
        :ok -> :ok
        {:ok, _result} -> :ok
        {:error, reason} -> {:permanent_error, reason}
      end
    rescue
      exception -> {:retryable_error, {:exception, Exception.message(exception)}}
    end
  end

  defp default_local_dispatch("notifyRepoUpdate", payload),
    do: Pesque.Space.handle_local_notification(:notify_repo_update, payload)

  defp default_local_dispatch("notifySpaceUpdate", payload),
    do: Pesque.Space.handle_local_notification(:notify_space_update, payload)

  defp default_local_dispatch("confirmRegistration", payload),
    do: Pesque.Space.handle_local_notification(:confirm_registration, payload)

  defp default_local_dispatch("notifyCredentialsRevoked", payload),
    do: Pesque.Space.handle_local_notification(:notify_credentials_revoked, payload)

  defp default_local_dispatch(endpoint, _payload), do: {:error, {:unknown_endpoint, endpoint}}

  defp dispatch_http(item, opts) do
    http_client =
      Keyword.get(opts, :http_client) ||
        Application.get_env(:pesque, :space_http_client, Pesque.HTTP)

    with {:ok, url} <- build_endpoint_url(item.target_pds, item.endpoint),
         %URI{scheme: scheme, host: host} = uri
         when scheme in ["http", "https"] and is_binary(host) <-
           URI.parse(url) do
      headers = [
        {"content-type", "application/json"},
        {"accept", "application/json"}
      ]

      case http_client.request(uri, :post, headers, item.payload_json, timeout: 5_000) do
        {:ok, status, _headers, _body} when status in 200..299 ->
          :ok

        {:ok, status, _headers, _body} when status in [408, 429] or status >= 500 ->
          {:retryable_error, {:http_status, status}}

        {:ok, status, _headers, _body} ->
          {:permanent_error, {:http_status, status}}

        {:error, reason} ->
          {:retryable_error, reason}
      end
    else
      _other ->
        {:permanent_error, :invalid_target_url}
    end
  end

  defp build_endpoint_url(target_pds, endpoint) do
    case Map.get(@endpoint_nsids, endpoint) do
      nil ->
        {:error, :unknown_endpoint}

      nsid ->
        base = String.trim_trailing(target_pds, "/")
        {:ok, "#{base}/xrpc/#{nsid}"}
    end
  end

  defp local_target?("local"), do: true

  defp local_target?(target_pds) when is_binary(target_pds) do
    local_origin = local_pds_origin()

    is_binary(local_origin) and
      String.trim_trailing(String.downcase(target_pds), "/") ==
        String.trim_trailing(String.downcase(local_origin), "/")
  end

  defp local_target?(_target_pds), do: false

  defp local_pds_origin do
    case Application.get_env(:pesque, :pds_origin) do
      origin when is_binary(origin) and origin != "" ->
        origin

      _other ->
        case PesqueWeb.Endpoint.url() do
          url when is_binary(url) and url != "" -> url
          _ -> nil
        end
    end
  rescue
    _ -> nil
  end

  defp expired?(item, now) do
    case DateTime.from_iso8601(item.created_at) do
      {:ok, created_dt, _offset} ->
        DateTime.diff(now, created_dt, :second) > max_age_seconds(item.endpoint)

      _other ->
        false
    end
  end

  defp format_reason(reason) when is_binary(reason), do: String.slice(reason, 0, 250)
  defp format_reason(reason), do: reason |> inspect() |> String.slice(0, 250)
end
