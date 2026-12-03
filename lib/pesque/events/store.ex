defmodule Pesque.Events.Store do
  @moduledoc false

  import Ecto.Query

  alias Pesque.Repo
  alias Pesque.RepoStore.Event
  alias Pesque.Storage.SQLite

  @event_seq_key "event:seq"

  def max_seq do
    Repo.one(from e in Event, select: max(e.seq)) || 0
  end

  @doc """
  The durable firehose cursor, including events removed by retention.

  Older databases without the sequence metadata fall back to the event table's
  maximum seq.
  """
  def event_cursor, do: event_seq_mark()

  @doc """
  The next event sequence number: one past the mark.

  The mark is read and written inside the same transaction that inserts the
  event it belongs to, so two writers cannot claim the same number and a
  rollback takes the mark back. A database written before the mark existed
  has no row here, so the log's own maximum is the floor rather than zero.
  """
  def claim_event_seq, do: event_seq_mark() + 1

  defp event_seq_mark do
    case SQLite.get_meta(@event_seq_key) do
      nil -> max_seq()
      value -> String.to_integer(value)
    end
  end

  @doc """
  Inserts one event row with its payload already encoded, and moves the mark
  onto its seq.

  A seq the log already holds is answered with a rollback rather than raised:
  the frame would go out describing a commit under a number a consumer has
  already seen, so the caller has to treat it as a failed write rather than as
  a crash.
  """
  def insert_event!(did, seq, payload) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    case Repo.insert_all(
           Event,
           [%{seq: seq, did: did, payload: payload, inserted_at: now}],
           on_conflict: :nothing,
           conflict_target: [:seq],
           returning: [:seq]
         ) do
      {1, [event]} ->
        # Frames go out in seq order, so the last insert of a commit is the
        # highest one and the mark never moves backwards.
        SQLite.put_meta!(@event_seq_key, Integer.to_string(seq))

        event.seq

      {0, _} ->
        Repo.rollback(:event_seq_taken)
    end
  end

  def events_after(cursor, limit \\ 10_000) do
    Repo.all(
      from e in Event,
        where: e.seq > ^cursor,
        order_by: e.seq,
        limit: ^limit,
        select: e.payload
    )
  end

  @doc """
  The count and combined payload size for the event interval after `cursor`
  through `target_seq`. Neither aggregate reads payload values into the caller.
  """
  def event_stats(cursor, target_seq) do
    {count, bytes} =
      Repo.one(
        from e in Event,
          where: e.seq > ^cursor and e.seq <= ^target_seq,
          select: {count(), sum(fragment("length(?)", e.payload))}
      )

    {count, bytes || 0}
  end

  @doc """
  The event rows in `(cursor, target_seq]`, ordered by seq and capped at limit.
  """
  def event_rows_between(cursor, target_seq, limit) do
    Repo.all(
      from e in Event,
        where: e.seq > ^cursor and e.seq <= ^target_seq,
        order_by: e.seq,
        limit: ^limit,
        select: {e.seq, e.payload}
    )
  end

  def oldest_seq do
    Repo.one(from e in Event, select: min(e.seq))
  end

  @doc """
  The event rows a DID owns. The deletion summary reports the count, and the
  rows themselves survive the account (delete_repo_data!/1 keeps the firehose
  log), so this is how much of the log speaks for a DID, not how much will go.
  """
  def event_count(did) do
    Repo.one(from e in Event, where: e.did == ^did, select: count(e.seq)) || 0
  end

  @doc """
  Deletes events older than `datetime`, answering how many rows went.

  The seq of the surviving rows is never renumbered: the mark the next seq is
  claimed from lives in meta, so an emptied log still hands out numbers above
  every one it ever held, and a cursor inside the deleted window already gets
  an OutdatedCursor frame from the firehose replay.
  """
  def delete_events_before(datetime) do
    {count, _} = Repo.delete_all(from e in Event, where: e.inserted_at < ^datetime)
    count
  end
end
