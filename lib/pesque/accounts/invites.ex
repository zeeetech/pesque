defmodule Pesque.Accounts.Invites do
  @moduledoc false

  import Ecto.Query

  alias Pesque.Accounts.InviteCode
  alias Pesque.Base32
  alias Pesque.Repo

  @max_code_count 1_000
  @max_use_count 1_000

  def create_invite_codes(code_count, use_count, for_accounts \\ [])

  def create_invite_codes(code_count, use_count, for_accounts)
      when is_integer(code_count) and code_count > 0 and code_count <= @max_code_count and
             is_integer(use_count) and use_count > 0 and use_count <= @max_use_count and
             is_list(for_accounts) do
    accounts = if for_accounts == [], do: [nil], else: for_accounts

    groups =
      for account <- accounts do
        restricted = if account, do: [account], else: nil
        %{account: account, codes: insert_codes(code_count, use_count, restricted)}
      end

    {:ok, groups}
  end

  # The bound is part of the guard rather than a check after it, so an
  # over-large count falls through to the clause naming the count rather than
  # being answered as a bad use_count.

  def create_invite_codes(code_count, _use_count, for_accounts)
      when is_integer(code_count) and code_count > 0 and code_count <= @max_code_count and
             is_list(for_accounts) do
    {:error, :invalid_use_count}
  end

  def create_invite_codes(code_count, _use_count, for_accounts)
      when is_integer(code_count) and is_list(for_accounts) do
    {:error, :invalid_code_count}
  end

  def create_invite_codes(_code_count, _use_count, _for_accounts),
    do: {:error, :invalid_code_count}

  defp insert_codes(code_count, use_count, restricted) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    rows =
      for _ <- 1..code_count do
        row = %{code: random_code(), use_count: use_count, uses: 0, inserted_at: now}

        # Left out rather than written as nil, because the adapter dumps a nil
        # array as the JSON string "null" and the claim query asks IS NULL.
        if restricted, do: Map.put(row, :for_accounts, restricted), else: row
      end

    {_count, inserted} =
      Repo.insert_all(InviteCode, rows, on_conflict: :nothing, returning: [:code])

    Enum.map(inserted, & &1.code)
  end

  # Claims one use of an invite code for `did`. A code with no uses left, one
  # no row names, and one restricted to other DIDs all answer
  # {:error, :invalid_invite_code}; the conditional update means two callers
  # racing for the last use of a code produce one account rather than two,
  # and the restriction and the count are one statement.

  def consume(code, did), do: consume_invite_code(code, did)

  defp consume_invite_code(code, did) when is_binary(code) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {count, _} =
      from(i in InviteCode,
        where: i.code == ^code and i.uses < i.use_count,
        where: is_nil(i.for_accounts) or ^did in i.for_accounts
      )
      |> Repo.update_all(inc: [uses: 1], set: [used_at: now, used_by: did])

    if count == 1, do: :ok, else: {:error, :invalid_invite_code}
  end

  defp consume_invite_code(_code, _did), do: {:error, :invalid_invite_code}

  # Undoes one claimed use when account creation fails after the invite code
  # was claimed. The first update targets that account's own claim; the fallback
  # only decrements when a multi-use code's used_by has since moved to another
  # account, so that account's marker is kept and uses never drops below 0.

  def release(code, did) when is_binary(code) and is_binary(did) do
    {count, _} =
      from(i in InviteCode,
        where: i.code == ^code and i.uses > 0 and i.used_by == ^did
      )
      |> Repo.update_all(inc: [uses: -1], set: [used_by: nil, used_at: nil])

    if count == 0 do
      from(i in InviteCode, where: i.code == ^code and i.uses > 0)
      |> Repo.update_all(inc: [uses: -1])
    end

    :ok
  end

  def release(_code, _did), do: :ok

  # Checked before anything else is touched, because the changeset would
  # otherwise reject it after a key file had already been claimed.

  def invite_codes_for(did, opts \\ []) when is_binary(did) do
    query =
      from i in InviteCode,
        where: ^did in i.for_accounts,
        order_by: [asc: i.inserted_at]

    query =
      if Keyword.get(opts, :include_used, true),
        do: query,
        else: where(query, [i], i.uses < i.use_count)

    Repo.all(query)
  end

  def list_invite_codes(opts \\ []) do
    query =
      from i in InviteCode,
        order_by: [asc: i.inserted_at, asc: i.code]

    query =
      if Keyword.get(opts, :include_used, false),
        do: query,
        else: where(query, [i], i.uses < i.use_count)

    Repo.all(query)
  end

  def revoke_invite_code(code) when is_binary(code) do
    code = String.trim(code)

    if code == "" do
      {:error, :invite_code_required}
    else
      {count, _} =
        Repo.delete_all(
          from i in InviteCode,
            where: i.code == ^code
        )

      if count == 1, do: :ok, else: {:error, :not_found}
    end
  end

  def revoke_invite_code(_other), do: {:error, :invite_code_required}

  defp random_code, do: Base32.encode(:crypto.strong_rand_bytes(5))
end
