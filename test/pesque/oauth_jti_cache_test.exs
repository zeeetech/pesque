defmodule Pesque.OAuth.JtiCacheTest do
  use ExUnit.Case, async: false

  alias Pesque.OAuth.JtiCache

  test "the same scoped jti can be inserted once" do
    jti = "cache-test-#{System.unique_integer([:positive])}"

    assert :ok = JtiCache.check_and_put(:test, jti, 60)
    assert {:error, :replayed_jti} = JtiCache.check_and_put(:test, jti, 60)
    assert :ok = JtiCache.check_and_put(:other_scope, jti, 60)
  end
end
