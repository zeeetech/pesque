defmodule Pesque.OAuth.JtiCacheTest do
  use ExUnit.Case, async: false

  alias Pesque.OAuth.JtiCache

  test "the same scoped jti can be inserted once" do
    jti = "cache-test-#{System.unique_integer([:positive])}"

    assert :ok = JtiCache.check_and_put(:test, jti, 60)
    assert {:error, :replayed_jti} = JtiCache.check_and_put(:test, jti, 60)
    assert :ok = JtiCache.check_and_put(:other_scope, jti, 60)
  end

  test "an absent, empty, or oversized jti is refused" do
    assert {:error, :invalid_jti} = JtiCache.check_and_put(:test, nil, 60)
    assert {:error, :invalid_jti} = JtiCache.check_and_put(:test, "", 60)

    assert {:error, :invalid_jti} =
             JtiCache.check_and_put(:test, String.duplicate("a", 257), 60)
  end

  test "a full cache still answers a replay before it answers full" do
    set_max_entries(2)

    first = jti("first")
    second = jti("second")

    assert :ok = JtiCache.check_and_put(:test, first, 60)
    assert :ok = JtiCache.check_and_put(:test, second, 60)

    assert {:error, :replayed_jti} = JtiCache.check_and_put(:test, first, 60)
    assert {:error, :replay_cache_full} = JtiCache.check_and_put(:test, jti("third"), 60)
  end

  test "the inline sweep frees expired entries when the cache is full" do
    set_max_entries(2)

    assert :ok = JtiCache.check_and_put(:test, jti("expiring-first"), 1)
    assert :ok = JtiCache.check_and_put(:test, jti("expiring-second"), 1)

    Process.sleep(1_100)

    assert :ok = JtiCache.check_and_put(:test, jti("after-sweep"), 60)
  end

  defp set_max_entries(max_entries) do
    previous = Application.get_env(:pesque, :jti_cache_max_entries)
    JtiCache.clear()
    Application.put_env(:pesque, :jti_cache_max_entries, max_entries)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:pesque, :jti_cache_max_entries),
        else: Application.put_env(:pesque, :jti_cache_max_entries, previous)

      JtiCache.clear()
    end)
  end

  defp jti(label), do: "#{label}-#{System.unique_integer([:positive])}"
end
