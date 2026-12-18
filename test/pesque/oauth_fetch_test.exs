defmodule Pesque.OAuth.FetchTest do
  @moduledoc """
  The address guard in front of every OAuth metadata fetch. A client_id is a
  URL a stranger chose, so every address it resolves to must be public, both
  A and AAAA, and an IP literal must be rejected before any lookup runs.
  """

  use ExUnit.Case, async: true

  alias Pesque.OAuth.Fetch

  describe "public_address?/1" do
    test "rejects every multicast and reserved IPv4 first octet from 224 through 255" do
      for first <- 224..255 do
        address = {first, 1, 2, 3}

        refute Fetch.public_address?(address),
               "accepted non-public IPv4 address #{inspect(address)}"
      end

      for address <- [
            {224, 0, 0, 1},
            {239, 255, 255, 250},
            {240, 0, 0, 1},
            {255, 255, 255, 255}
          ] do
        refute Fetch.public_address?(address),
               "accepted non-public IPv4 address #{inspect(address)}"
      end
    end

    test "accepts public IPv4 addresses" do
      for address <- [
            {1, 1, 1, 1},
            {93, 184, 216, 34},
            {223, 255, 255, 1}
          ] do
        assert Fetch.public_address?(address),
               "rejected public IPv4 address #{inspect(address)}"
      end
    end

    test "rejects non-public IPv6 addresses" do
      for address <- [
            {0, 0, 0, 0, 0, 0, 0, 0},
            {0, 0, 0, 0, 0, 0, 0, 1},
            {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001},
            {0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, 0xA9FE},
            {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001},
            {0xFC00, 0, 0, 0, 0, 0, 0, 1},
            {0xFD12, 0x3456, 0, 0, 0, 0, 0, 1},
            {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            {0xFEBF, 0, 0, 0, 0, 0, 0, 1},
            {0xFF02, 0, 0, 0, 0, 0, 0, 1},
            {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
            {0x0100, 0, 0, 0, 0, 0, 0, 1},
            {0x0064, 0xFF9B, 0, 0, 0, 0, 0, 1}
          ] do
        refute Fetch.public_address?(address),
               "accepted non-public IPv6 address #{inspect(address)}"
      end
    end

    test "accepts public IPv6 and public IPv4-mapped IPv6 addresses" do
      for address <- [
            {0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111},
            {0, 0, 0, 0, 0, 0xFFFF, 0x0101, 0x0101}
          ] do
        assert Fetch.public_address?(address),
               "rejected public IPv6 address #{inspect(address)}"
      end
    end
  end

  describe "check_address/2" do
    test "queries both A and AAAA and refuses a public A with a private AAAA" do
      test_pid = self()

      for {host, private_aaaa} <- [
            {"mixed-loopback.example", {0, 0, 0, 0, 0, 0, 0, 1}},
            {"mixed-ula.example", {0xFD00, 0, 0, 0, 0, 0, 0, 1}}
          ] do
        lookup = fn asked_host, type ->
          send(test_pid, {:lookup, asked_host, type})

          case type do
            :a -> [{1, 1, 1, 1}]
            :aaaa -> [private_aaaa]
          end
        end

        assert {:error, :forbidden_address} = Fetch.check_address(host, lookup),
               "accepted a mixed public/private DNS answer for #{host}"

        assert_received {:lookup, ^host, :a}
        assert_received {:lookup, ^host, :aaaa}
      end
    end

    test "accepts a host with no A answer and a public AAAA answer" do
      test_pid = self()
      host = "ipv6-only.example"

      lookup = fn asked_host, type ->
        send(test_pid, {:lookup, asked_host, type})

        case type do
          :a -> []
          :aaaa -> [{0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111}]
        end
      end

      assert :ok = Fetch.check_address(host, lookup)
      assert_received {:lookup, ^host, :a}
      assert_received {:lookup, ^host, :aaaa}
    end

    test "rejects non-public IP literals without resolving them" do
      lookup = fn _host, _type -> flunk("an IP literal must not be resolved") end

      for host <- [
            "127.0.0.1",
            "169.254.169.254",
            "::1",
            "[::1]",
            "225.0.0.1"
          ] do
        assert {:error, :forbidden_address} = Fetch.check_address(host, lookup),
               "accepted non-public IP literal #{inspect(host)}"
      end
    end

    test "reports nxdomain when neither A nor AAAA answers" do
      test_pid = self()
      host = "missing.example"

      lookup = fn asked_host, type ->
        send(test_pid, {:lookup, asked_host, type})
        []
      end

      assert {:error, {:client_metadata_unreachable, :nxdomain}} =
               Fetch.check_address(host, lookup)

      assert_received {:lookup, ^host, :a}
      assert_received {:lookup, ^host, :aaaa}
    end
  end
end
