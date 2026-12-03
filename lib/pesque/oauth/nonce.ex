defmodule Pesque.OAuth.Nonce do
  @moduledoc """
  The server-issued DPoP nonce, which the atproto profile makes mandatory.

  One nonce is live for the whole server, which the spec allows: it binds a
  proof to this authorization server, not to a session. The current nonce and
  its predecessor live in an ETS table owned by this process. A restart mints
  a fresh nonce, which is harmless because clients retry on `use_dpop_nonce`.
  """

  use GenServer

  @table __MODULE__
  @max_age_seconds 180

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    {:ok, %{max_age_seconds: Keyword.get(opts, :max_age_seconds, @max_age_seconds)}}
  end

  @doc """
  The nonce to hand out right now, minting or rotating one when needed.

  Rotating means a client that asks twice in a row is handed the same nonce,
  and a client that has been idle long enough is handed a new one without
  having asked.
  """
  def current do
    case live(now()) do
      %{nonce: nonce} -> nonce
      nil -> GenServer.call(__MODULE__, :current)
    end
  end

  @doc """
  Whether a proof's nonce is one this server issued and has not retired.

  A missing nonce and a wrong one are the same failure and answer the same way:
  `use_dpop_nonce`, with the live nonce in the response header. A client that
  retries with it is doing exactly what RFC 9449 section 8 describes.
  """
  def check(nil), do: {:error, :use_dpop_nonce}

  def check(nonce) when is_binary(nonce) do
    case live(now()) do
      %{nonce: ^nonce} -> :ok
      %{previous: ^nonce} -> :ok
      _ -> {:error, :use_dpop_nonce}
    end
  end

  def check(_nonce), do: {:error, :use_dpop_nonce}

  @impl true
  def handle_call(:current, _from, state) do
    now = now()

    nonce =
      case live(now) do
        %{nonce: nonce} ->
          nonce

        nil ->
          next = rotate(now, state.max_age_seconds)
          :ets.insert(@table, {:nonce, next})
          next.nonce
      end

    {:reply, nonce, state}
  end

  # This is an internal server call, primarily useful when a rotation is
  # explicitly required. Request handling normally rotates from current/0
  # only after the current nonce expires.
  def handle_call(:rotate, _from, state) do
    next = rotate(now(), state.max_age_seconds)
    :ets.insert(@table, {:nonce, next})
    {:reply, next.nonce, state}
  end

  defp live(now) do
    case lookup() do
      [{:nonce, %{expires_at: expires_at} = state}] ->
        if DateTime.after?(expires_at, now), do: state, else: nil

      _ ->
        nil
    end
  end

  defp rotate(now, max_age_seconds) do
    previous =
      case lookup() do
        [{:nonce, %{nonce: nonce}}] -> nonce
        _ -> nil
      end

    %{
      nonce: generate(),
      previous: previous,
      expires_at: DateTime.add(now, max_age_seconds, :second)
    }
  end

  defp lookup do
    :ets.lookup(@table, :nonce)
  rescue
    ArgumentError -> []
  end

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)

  defp generate, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
end
