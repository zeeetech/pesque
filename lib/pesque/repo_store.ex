defmodule Pesque.RepoStore do
  @moduledoc "All SQL for the repository layer lives here."

  alias Pesque.Events.Store
  alias Pesque.Repo.Blobs
  alias Pesque.Repo.Blocks
  alias Pesque.Repo.Records
  alias Pesque.Storage.SQLite

  defdelegate record_cid(arg1, arg2, arg3), to: Records
  defdelegate record_cids(arg1, arg2), to: Records
  defdelegate records_for(arg1), to: Records
  defdelegate get_record(arg1, arg2, arg3), to: Records
  defdelegate list_records(arg1, arg2, arg3, arg4, arg5), to: Records
  defdelegate collections_for(arg1), to: Records
  defdelegate repos_by_collection(arg1, arg2, arg3), to: Records
  defdelegate put_record!(arg1, arg2, arg3, arg4, arg5), to: Records
  defdelegate delete_record!(arg1, arg2, arg3), to: Records
  defdelegate records_with_data(arg1), to: Records
  defdelegate all_records_with_data(), to: Records
  defdelegate delete_records!(arg1), to: Records
  defdelegate record_count(arg1), to: Records
  defdelegate get_block(arg1, arg2), to: Blocks
  defdelegate fetch_block(arg1, arg2), to: Blocks
  defdelegate block_fetcher(arg1), to: Blocks
  defdelegate blocks_for(arg1), to: Blocks
  defdelegate blocks_map(arg1), to: Blocks
  defdelegate block_cids(arg1), to: Blocks
  defdelegate blocks_by_cids(arg1, arg2), to: Blocks
  defdelegate block_stats(arg1, arg2), to: Blocks
  defdelegate blocks_for_key(arg1, arg2), to: Blocks
  defdelegate blocks_for_path(arg1, arg2), to: Blocks
  defdelegate block_count(arg1), to: Blocks
  defdelegate sweep_blocks!(arg1), to: Blocks
  defdelegate delete_blocks!(arg1), to: Blocks
  defdelegate insert_blocks!(arg1, arg2), to: Blocks
  defdelegate put_blob!(arg1, arg2, arg3, arg4), to: Blobs
  defdelegate get_blob(arg1, arg2), to: Blobs
  defdelegate blobs_before(arg1), to: Blobs
  defdelegate delete_blob(arg1, arg2), to: Blobs
  defdelegate blob_cids(arg1, arg2, arg3), to: Blobs
  defdelegate blob_cids(arg1, arg2, arg3, arg4), to: Blobs
  defdelegate max_seq(), to: Store
  defdelegate event_cursor(), to: Store
  defdelegate claim_event_seq(), to: Store
  defdelegate insert_event!(arg1, arg2, arg3), to: Store
  defdelegate events_after(cursor, limit \\ 10_000), to: Store
  defdelegate event_stats(arg1, arg2), to: Store
  defdelegate event_rows_between(arg1, arg2, arg3), to: Store
  defdelegate oldest_seq(), to: Store
  defdelegate event_count(arg1), to: Store
  defdelegate delete_events_before(arg1), to: Store
  defdelegate delete_repo_data!(arg1), to: SQLite
  defdelegate get_meta(arg1), to: SQLite
  defdelegate put_meta!(arg1, arg2), to: SQLite
  defdelegate put_head!(arg1, arg2), to: SQLite
  defdelegate repo_rev(arg1), to: SQLite
  defdelegate all_repo_heads(), to: SQLite
  defdelegate list_users(), to: SQLite
  defdelegate vacuum_into(arg1, arg2), to: SQLite
  defdelegate write_lock(db_path, busy_timeout_ms \\ 5_000), to: SQLite
end
