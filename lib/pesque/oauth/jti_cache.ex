defmodule Pesque.OAuth.JtiCache do
  @moduledoc """
  A node-local, expiring replay cache for OAuth proof identifiers.

  The table is owned by this process and kept public so checks use atomic ETS
  operations directly. The owner periodically removes expired entries.
  """

  use GenServer

  @table :pesque_oauth_jti_cache
  @sweep_interval :timer.seconds(60)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))
  end

  @doc "Atomically records a JTI until its replay window expires."
  def check_and_put(scope, jti, ttl_seconds)
      when is_integer(ttl_seconds) and ttl_seconds > 0 do
    key = {scope, jti}
    now = System.monotonic_time(:second)
    expires_at = now + ttl_seconds

    if :ets.insert_new(@table, {key, expires_at}) do
      :ok
    else
      replace_expired(key, now, expires_at)
    end
  end

  @doc "Clears the replay cache, primarily for isolated tests."
  def clear do
    GenServer.call(__MODULE__, :clear)
  end

  @impl true
  def init(:ok) do
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    schedule_sweep()
    {:ok, nil}
  end

  @impl true
  def handle_call(:clear, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:second)
    :ets.select_delete(@table, [{{:_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval)

  defp replace_expired(key, now, expires_at) do
    case :ets.lookup(@table, key) do
      [{^key, previous_expiry}] when previous_expiry <= now ->
        case :ets.select_replace(@table, [{{key, previous_expiry}, [], [{key, expires_at}]}]) do
          1 -> :ok
          0 -> replace_expired(key, now, expires_at)
        end

      [{^key, _previous_expiry}] ->
        {:error, :replayed_jti}

      [] ->
        if :ets.insert_new(@table, {key, expires_at}),
          do: :ok,
          else: replace_expired(key, now, expires_at)
    end
  end
end
