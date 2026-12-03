defmodule Pesque.OAuth.NonceTest do
  use ExUnit.Case, async: false

  alias Pesque.OAuth.Nonce

  test "generates one nonce and validates only current or previous values" do
    nonce = Nonce.current()

    assert is_binary(nonce)
    assert Nonce.current() == nonce
    assert Nonce.check(nonce) == :ok
    assert Nonce.check(nil) == {:error, :use_dpop_nonce}
    assert Nonce.check("not-issued") == {:error, :use_dpop_nonce}
    assert Nonce.check(123) == {:error, :use_dpop_nonce}
  end

  test "rotation keeps the previous nonce valid while the new nonce is live" do
    previous = Nonce.current()
    current = GenServer.call(Nonce, :rotate)

    refute current == previous
    assert Nonce.check(current) == :ok
    assert Nonce.check(previous) == :ok

    next = GenServer.call(Nonce, :rotate)

    refute next == current
    assert Nonce.check(next) == :ok
    assert Nonce.check(current) == :ok
    assert Nonce.check(previous) == {:error, :use_dpop_nonce}
  end

  test "stores nonce state in the supervised ETS table, not persistent_term" do
    nonce = Nonce.current()

    assert :ets.info(Nonce, :owner) == Process.whereis(Nonce)
    assert :ets.info(Nonce, :type) == :set
    assert :ets.info(Nonce, :protection) == :protected
    assert :persistent_term.get({Nonce, :nonce}, nil) == nil
    assert Nonce.check(nonce) == :ok
  end
end
