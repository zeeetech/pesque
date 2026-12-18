defmodule Pesque.Backup do
  @moduledoc """
  A live-safe backup of the data directory, and a cold restore over it.

  Backup snapshots the database with `VACUUM INTO` first, then tars the keys,
  the blobs and the secret out of the data directory: live-safe because an
  upload writes the file before the row that serves it, so the worst a race
  with a running upload can do is put an orphan file in the archive.
  """

  alias Pesque.RepoStore

  @manifest_format "pesque-backup"
  @manifest_version 1

  # In the archive once, as the staging snapshot: the data directory's copy
  # stays out of the tar, or a second, live member would overwrite the
  # snapshot when the archive is extracted.
  @database "pesque.db"

  # What a booted server always has.
  @files [@database, "server.secret"]
  @dirs ["keys", "blobs"]

  # Swap order: each entry moves aside before its replacement lands. The
  # optional entry may be absent from the archive, in which case the running
  # one is still removed, so the restored data directory holds exactly what
  # the archive carried.
  @required_entries ["pesque.db", "server.secret", "keys", "blobs"]
  @swap_order @required_entries

  # A stale -wal beside the restored database would have SQLite replay the
  # old writes onto it, so the sidecars move aside under the name the old
  # database would look for if it is ever renamed back.
  @db_sidecars ["pesque.db-wal", "pesque.db-shm"]

  @doc """
  Creates `pesque-backup-<stamp>.tar.gz` in `out_dir` and answers its path.

  Refuses a data directory that is missing a piece every booted server has:
  an archive that looks complete and restores into a server that cannot boot
  is worse than a refused backup.
  """
  def create(data_dir, out_dir) do
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")
    archive = Path.join(out_dir, "pesque-backup-#{stamp}.tar.gz")

    # Staging lives under out_dir, not the system tmp dir: that is tmpfs on
    # common systemd hosts, and a database that outgrows it would fail every
    # backup, and with it every update that runs a backup first.
    staging = Path.join(out_dir, ".pesque-backup-staging-#{System.unique_integer([:positive])}")

    try do
      with :ok <- File.mkdir_p(out_dir),
           :ok <- required(data_dir),
           :ok <- File.mkdir_p(staging),
           :ok <- File.chmod(staging, 0o700),
           :ok <-
             RepoStore.vacuum_into(
               Path.join(data_dir, @database),
               Path.join(staging, @database)
             ),
           :ok <- write_manifest(staging) do
        tar(staging, data_dir, archive)
      end
    after
      _ = File.rm_rf(staging)
    end
  end

  @doc """
  Reads an archive's manifest and entry names without extracting it.

  The dry run's whole read: the manifest is the only member pulled out of the
  tar, so inspecting a large archive costs its index and one small file, and
  the checks answer the same refusals restore/2 would. The entries are the
  archive's member names from its root, which is where restore's staging
  puts them relative to the data directory.
  """
  def inspect_archive(archive) do
    with {:ok, entries} <- table(archive),
         {:ok, body} <- manifest_body(archive, entries),
         {:ok, manifest} <- decode_manifest(body),
         :ok <- check_format(manifest),
         :ok <- check_version(manifest),
         :ok <- check_entry_names(entries) do
      {:ok, %{manifest: manifest, entries: entries}}
    end
  end

  @doc """
  Verifies `archive` and swaps it into `data_dir` cold.

  Refuses an archive whose manifest names a format or version this server
  does not know, and refuses to touch a database another process holds the
  write lock on. On success the data directory holds exactly what the
  archive carried; on any refusal nothing has moved.
  """
  def restore(data_dir, archive) do
    staged = Path.join(data_dir, ".pesque-restore-#{System.unique_integer([:positive])}")

    try do
      with :ok <- File.mkdir_p(data_dir),
           :ok <- File.chmod(data_dir, 0o700),
           :ok <- extract(archive, staged),
           :ok <- verify(staged),
           # An answer about the lock is only good for a moment, so it is
           # asked as late as the swap allows, not while a size-proportional
           # extraction still runs ahead of it.
           :ok <- check_lock(Path.join(data_dir, "pesque.db")) do
        case install(data_dir, staged) do
          :ok ->
            clear_old(data_dir)
            :ok

          {:error, _reason} = error ->
            error
        end
      end
    after
      _ = File.rm_rf(staged)
    end
  end

  @doc """
  The cold swap restore ends with: for every entry, the current file moves to
  `<name>.old` first and the staged one takes its name.

  Public because the state a crash mid-swap leaves is part of the contract:
  a name with nothing staged stops the swap the same way, and the `.old`
  files are the recovery.
  """
  def install(data_dir, staged_dir) do
    Enum.reduce_while(@swap_order, :ok, fn
      _name, {:error, _reason} = error -> {:halt, error}
      name, :ok -> {:cont, swap_one(data_dir, staged_dir, name)}
    end)
  end

  defp required(data_dir) do
    case Enum.filter(@files ++ @dirs, &(not File.exists?(Path.join(data_dir, &1)))) do
      [] -> :ok
      missing -> {:error, {:missing_data_dir_entries, Enum.sort(missing)}}
    end
  end

  defp write_manifest(staging) do
    manifest = %{
      "format" => @manifest_format,
      "version" => @manifest_version,
      "created_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "pesque_version" => Pesque.version()
    }

    File.write(Path.join(staging, "manifest.json"), JSON.encode!(manifest))
  end

  # Entries are named from the archive root whatever lives where on the host:
  # the manifest and the snapshot come from staging, the rest from the data
  # directory, so the big directories are read once and never copied.
  defp tar(staging, data_dir, archive) do
    entries =
      for {name, path} <-
            [
              {"manifest.json", Path.join(staging, "manifest.json")},
              {@database, Path.join(staging, @database)}
            ] ++
              data_dir_entries(data_dir) do
        {String.to_charlist(name), String.to_charlist(path)}
      end

    with :ok <- prepare_archive(archive) do
      case :erl_tar.create(String.to_charlist(archive), entries, [:compressed]) do
        :ok -> {:ok, archive}
        {:error, reason} -> {:error, {:tar, reason}}
      end
    end
  end

  defp prepare_archive(archive) do
    case :file.open(archive, [:write]) do
      {:ok, device} ->
        chmod_result = File.chmod(archive, 0o600)
        close_result = :file.close(device)

        case {chmod_result, close_result} do
          {:ok, :ok} -> :ok
          {{:error, reason}, _} -> {:error, {:tar, reason}}
          {:ok, {:error, reason}} -> {:error, {:tar, reason}}
        end

      {:error, reason} ->
        {:error, {:tar, reason}}
    end
  end

  # The database is not among these: it is already in the archive as the
  # staging snapshot, and a live member by the same name would overwrite it
  # when the archive is extracted.
  defp data_dir_entries(data_dir) do
    for name <- @files ++ @dirs,
        name != @database,
        path = Path.join(data_dir, name),
        File.exists?(path),
        do: {name, path}
  end

  # A short wait, not a polite one: the driver has already stopped the
  # service, so a held lock means something is still writing and restore
  # must not race it. One second is enough to tell mid-write from stopped.
  @lock_wait_ms 1_000

  defp check_lock(db) do
    if File.exists?(db) do
      RepoStore.write_lock(db, @lock_wait_ms)
    else
      :ok
    end
  end

  # Extraction lands inside the data directory, where the swap can rename.
  defp extract(archive, staged) do
    with :ok <- File.mkdir_p(staged),
         :ok <- File.chmod(staged, 0o700),
         :ok <- check_archive_entries(archive, staged) do
      case :erl_tar.extract(String.to_charlist(archive), [
             :compressed,
             cwd: String.to_charlist(staged)
           ]) do
        :ok -> :ok
        {:error, reason} -> {:error, {:bad_archive, reason}}
      end
    end
  end

  # An archive is attacker-controlled input, and the tar reader is happy to
  # write outside the cwd for a name that climbs out or to create a symlink
  # that later members follow. Every entry is checked before the first byte
  # is extracted: only regular files and directories, only relative names
  # that stay inside the staging directory.
  defp check_archive_entries(archive, staged) do
    case :erl_tar.table(String.to_charlist(archive), [:compressed, :verbose]) do
      {:ok, entries} ->
        staged = Path.expand(staged)

        Enum.reduce_while(entries, :ok, fn entry, :ok ->
          case safe_entry(entry, staged) do
            :ok -> {:cont, :ok}
            {:error, name} -> {:halt, {:error, {:bad_archive, {:unsafe_entry, name}}}}
          end
        end)

      {:error, reason} ->
        {:error, {:bad_archive, reason}}
    end
  rescue
    error -> {:error, {:bad_archive, Exception.message(error)}}
  end

  defp safe_entry({name, type, _size, _mtime, _mode, _uid, _gid}, staged)
       when type in [:regular, :directory] do
    with {:ok, name} <- entry_name(name),
         :ok <- check_entry_name(name),
         :ok <- check_entry_path(name, staged) do
      :ok
    end
  end

  defp safe_entry({name, _type, _size, _mtime, _mode, _uid, _gid}, _staged),
    do: {:error, entry_name!(name)}

  defp safe_entry(entry, _staged), do: {:error, inspect(entry)}

  defp entry_name(name) when is_list(name) do
    {:ok, List.to_string(name)}
  rescue
    _ -> {:error, inspect(name)}
  end

  defp entry_name(name), do: {:error, inspect(name)}

  defp entry_name!(name) do
    case entry_name(name) do
      {:ok, name} -> name
      {:error, inspected} -> inspected
    end
  end

  defp check_entry_name(""), do: {:error, ""}

  defp check_entry_name(name) do
    cond do
      String.starts_with?(name, ["/", "\\"]) ->
        {:error, name}

      String.contains?(name, <<0>>) ->
        {:error, name}

      Enum.any?(Path.split(name), &(&1 in ["..", "/"])) ->
        {:error, name}

      true ->
        :ok
    end
  end

  defp check_entry_path(name, staged) do
    expanded = Path.expand(name, staged)

    if expanded == staged or String.starts_with?(expanded, staged <> "/") do
      :ok
    else
      {:error, name}
    end
  end

  # Everything a boot needs, before anything moves. The keys and blobs
  # directories may be empty, but they have to be there: restore replaces
  # the data directory's contents, it does not merge with what is running.
  defp verify(staged) do
    with {:ok, manifest} <- read_manifest(staged),
         :ok <- check_format(manifest),
         :ok <- check_version(manifest) do
      check_entries(staged)
    end
  end

  defp read_manifest(staged) do
    case File.read(Path.join(staged, "manifest.json")) do
      {:ok, body} -> decode_manifest(body)
      {:error, _reason} -> {:error, {:bad_archive, :no_manifest}}
    end
  end

  defp decode_manifest(body) do
    case JSON.decode(body) do
      {:ok, %{} = manifest} -> {:ok, manifest}
      {:error, _reason} -> {:error, {:bad_archive, :manifest_not_json}}
    end
  end

  # The member names, as plain strings. Without :verbose a table entry is the
  # name alone, and the archive is read compressed because it is written so.
  defp table(archive) do
    case :erl_tar.table(String.to_charlist(archive), [:compressed]) do
      {:ok, entries} -> {:ok, Enum.map(entries, &to_string/1)}
      {:error, reason} -> {:error, {:bad_archive, reason}}
    end
  end

  # The manifest is the one member a dry run reads, out of the archive and
  # into memory: nothing is staged, nothing is extracted beside it.
  defp manifest_body(archive, entries) do
    if "manifest.json" in entries do
      case :erl_tar.extract(String.to_charlist(archive), [
             :compressed,
             :memory,
             files: [~c"manifest.json"]
           ]) do
        {:ok, [{_name, body}]} -> {:ok, body}
        {:error, reason} -> {:error, {:bad_archive, reason}}
      end
    else
      {:error, {:bad_archive, :no_manifest}}
    end
  end

  # The same refusal restore's check_entries gives, read from the member names
  # instead of a staged directory: a required name is either a member of its
  # own or the directory a member lives under.
  defp check_entry_names(entries) do
    case Enum.filter(@required_entries, &missing_entry?(entries, &1)) do
      [] -> :ok
      missing -> {:error, {:missing_entry, hd(Enum.sort(missing))}}
    end
  end

  defp missing_entry?(entries, name) do
    not Enum.any?(entries, &(&1 == name or String.starts_with?(&1, name <> "/")))
  end

  defp check_format(%{"format" => @manifest_format}), do: :ok
  defp check_format(_manifest), do: {:error, {:bad_archive, :unknown_format}}

  defp check_version(%{"version" => @manifest_version}), do: :ok

  defp check_version(%{"version" => version}),
    do: {:error, {:unsupported_backup_version, version}}

  defp check_version(_manifest), do: {:error, {:bad_archive, :no_version}}

  defp check_entries(staged) do
    case Enum.filter(@required_entries, &(not File.exists?(Path.join(staged, &1)))) do
      [] -> :ok
      missing -> {:error, {:missing_entry, hd(Enum.sort(missing))}}
    end
  end

  defp swap_one(data_dir, staged_dir, "pesque.db") do
    current = Path.join(data_dir, "pesque.db")

    with :ok <- move_aside(current, current <> ".old"),
         :ok <- move_sidecars(data_dir) do
      promote(staged_dir, "pesque.db", current)
    end
  end

  defp swap_one(data_dir, staged_dir, name) do
    current = Path.join(data_dir, name)

    with :ok <- move_aside(current, current <> ".old") do
      promote(staged_dir, name, current)
    end
  end

  # Nothing current means nothing to keep: a restore into an empty data
  # directory makes no `.old`.
  defp move_aside(current, old) do
    case File.rename(current, old) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, {:swap_failed, Path.basename(current), reason}}
    end
  end

  defp move_sidecars(data_dir) do
    Enum.reduce_while(@db_sidecars, :ok, fn sidecar, :ok ->
      current = Path.join(data_dir, sidecar)
      old = Path.join(data_dir, old_name(sidecar))

      case File.rename(current, old) do
        :ok -> {:cont, :ok}
        {:error, :enoent} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:swap_failed, sidecar, reason}}}
      end
    end)
  end

  defp promote(staged_dir, name, current) do
    case File.rename(Path.join(staged_dir, name), current) do
      :ok -> :ok
      {:error, :enoent} -> {:error, {:missing_staged, name}}
      {:error, reason} -> {:error, {:swap_failed, name, reason}}
    end
  end

  # A completed swap leaves the previous state in the `.old` names; the
  # archive is the way back, so the copies go.
  defp clear_old(data_dir) do
    for name <- @swap_order, do: _ = File.rm_rf(Path.join(data_dir, name) <> ".old")
    for sidecar <- @db_sidecars, do: _ = File.rm(Path.join(data_dir, old_name(sidecar)))

    :ok
  end

  defp old_name("pesque.db" <> suffix), do: "pesque.db.old" <> suffix
end
