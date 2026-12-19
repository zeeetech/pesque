defmodule Pesque.RateLimitTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias Pesque.RateLimit
  alias PesqueWeb.Plugs.RateLimit, as: Plug

  @limits Plug.init(bucket: :test, limit: 2, window: 60_000)
  @session_limits Plug.init(bucket: :session, limit: 2, window: 60_000)
  @read_limits Plug.init(bucket: :read, limit: 2, window: 60_000)
  @write_account_limits Plug.init(
                          bucket: :write,
                          limit: 1,
                          window: 60_000,
                          scope: :account
                        )
  @firehose_limits Plug.init(
                     bucket: :firehose,
                     limit: &Pesque.firehose_connection_rate_limit/0,
                     window: 60_000
                   )

  # The counter table is named, not owned, so a test can measure what a request
  # put into it.
  @table :pesque_rate_limit

  test "a call inside the limit is counted and one past it is refused" do
    key = unique()

    assert {:ok, 1} = RateLimit.hit(key, 2, 60_000)
    assert {:ok, 2} = RateLimit.hit(key, 2, 60_000)
    assert {:error, retry} = RateLimit.hit(key, 2, 60_000)
    assert retry in 1..60_000
  end

  # Fixed windows reset on a boundary, so without the reset the counters would
  # only ever fill up and every account would be locked out forever.
  test "a window that has passed starts over" do
    key = unique()

    assert {:ok, 1} = RateLimit.hit(key, 1, 20)
    assert {:error, _retry} = RateLimit.hit(key, 1, 20)

    Process.sleep(40)

    assert {:ok, 1} = RateLimit.hit(key, 1, 20)
  end

  test "two keys are counted apart" do
    assert {:ok, 1} = RateLimit.hit({:account, unique()}, 1, 60_000)
    assert {:ok, 1} = RateLimit.hit({:address, unique()}, 1, 60_000)
  end

  test "a call inside the limit passes through and says what is left" do
    conn = call("203.0.113.7")

    refute conn.halted
    assert get_resp_header(conn, "ratelimit-limit") == ["2"]
    assert get_resp_header(conn, "ratelimit-remaining") == ["1"]
    [reset] = get_resp_header(conn, "ratelimit-reset")
    assert String.to_integer(reset) in 1..60
  end

  # Remaining is read after the hit, not before it. A plug that counted twice
  # would spend the budget at half the advertised rate without ever refusing.
  test "a second call reports one less" do
    call("203.0.113.8")
    conn = call("203.0.113.8")

    assert get_resp_header(conn, "ratelimit-remaining") == ["0"]
  end

  test "a call past the limit is a 429 with a retry-after" do
    call("203.0.113.9")
    call("203.0.113.9")
    conn = call("203.0.113.9")

    assert conn.halted
    assert conn.status == 429
    assert get_resp_header(conn, "retry-after") != []
    assert JSON.decode!(conn.resp_body)["error"] == "RateLimitExceeded"
  end

  # Behind Caddy every request arrives from the proxy, so the socket address
  # would be one bucket the whole server shares.
  test "the forwarded address is the one that is counted" do
    call("203.0.113.10", forwarded: "198.51.100.1")
    call("203.0.113.10", forwarded: "198.51.100.1")

    refute call("203.0.113.10", forwarded: "198.51.100.2").halted
  end

  test "the rightmost forwarded address is used instead of the spoofable leftmost one" do
    refute call("unused", forwarded: "1.2.3.4, 203.0.113.99").halted
    refute call("unused", forwarded: "1.2.3.5, 203.0.113.99").halted
    assert call("unused", forwarded: "1.2.3.6, 203.0.113.99").halted
  end

  test "empty forwarded entries fall back to the socket address" do
    conn =
      conn(:get, "/")
      |> Map.put(:remote_ip, {192, 0, 2, 7})
      |> put_req_header("x-forwarded-for", " , ")

    assert Plug.client_address(conn) == "192.0.2.7"
  end

  test "an untrusted peer cannot spoof the client address with x-forwarded-for" do
    conn =
      conn(:get, "/")
      |> Map.put(:remote_ip, {198, 51, 100, 10})
      |> put_req_header("x-forwarded-for", "203.0.113.5")

    assert Plug.client_address(conn) == "198.51.100.10"
  end

  test "the default trusted loopback peers honor x-forwarded-for" do
    for remote_ip <- [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}] do
      conn =
        conn(:get, "/")
        |> Map.put(:remote_ip, remote_ip)
        |> put_req_header("x-forwarded-for", "203.0.113.5")

      assert Plug.client_address(conn) == "203.0.113.5"
    end
  end

  test "a configured trusted proxy honors x-forwarded-for and other peers do not" do
    put_trusted_proxies([{{10, 0, 0, 0}, 8}])

    trusted =
      conn(:get, "/")
      |> Map.put(:remote_ip, {10, 1, 2, 3})
      |> put_req_header("x-forwarded-for", "203.0.113.5")

    assert Plug.client_address(trusted) == "203.0.113.5"

    untrusted =
      conn(:get, "/")
      |> Map.put(:remote_ip, {192, 0, 2, 5})
      |> put_req_header("x-forwarded-for", "203.0.113.5")

    assert Plug.client_address(untrusted) == "192.0.2.5"
  end

  test "dual-stack IPv4-mapped IPv6 peers match IPv4 trusted proxies and normalize when untrusted" do
    # ::ffff:127.0.0.1 matches default 127.0.0.1
    loopback_v6 =
      conn(:get, "/")
      |> Map.put(:remote_ip, {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 0x0001})
      |> put_req_header("x-forwarded-for", "203.0.113.5")

    assert Plug.client_address(loopback_v6) == "203.0.113.5"

    # ::ffff:172.18.0.3 matches 172.16.0.0/12
    put_trusted_proxies([{{172, 16, 0, 0}, 12}])

    bridge_v6 =
      conn(:get, "/")
      |> Map.put(:remote_ip, {0, 0, 0, 0, 0, 0xFFFF, 0xAC12, 0x0003})
      |> put_req_header("x-forwarded-for", "203.0.113.9")

    assert Plug.client_address(bridge_v6) == "203.0.113.9"

    # Untrusted ::ffff:198.51.100.10 ignores x-forwarded-for and normalizes to IPv4
    untrusted_v6 =
      conn(:get, "/")
      |> Map.put(:remote_ip, {0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x640A})
      |> put_req_header("x-forwarded-for", "203.0.113.9")

    assert Plug.client_address(untrusted_v6) == "198.51.100.10"
  end

  # The spec counts both, and they are counted in one pass: a limit met by the
  # account refuses even when the address has budget left.
  test "an account and an address are two keys, not one" do
    options = [did: "did:web:a"]

    refute call("203.0.113.11", options).halted
    refute call("203.0.113.11", options).halted
    assert call("203.0.113.11", options).halted
  end

  # createAccount takes handle, not identifier, so keying the account on
  # identifier alone left it counted on the spoofable address alone. Rotating
  # x-forwarded-for used to lift the ceiling entirely on an endpoint that runs
  # argon2 and claims a keypair.
  test "rotating the forwarded address does not lift the createAccount limit" do
    params = %{
      "handle" => "alice.test",
      "email" => "alice@example.com",
      "password" => "hunter2hunter2"
    }

    for address <- ~w(203.0.113.20 203.0.113.21) do
      refute create_account_call(address, params).halted
    end

    assert create_account_call("203.0.113.22", params).halted
  end

  # The invite code is what a closed registration makes scarce, so it is a
  # budget of its own rather than a field of the handle's: a code spent on three
  # different handles has bought three accounts, which is what the code's use
  # count is for.
  test "an invite code is a budget of its own" do
    one = %{"handle" => "bob.test", "inviteCode" => "invite-one"}
    two = %{"handle" => "carol.test", "inviteCode" => "invite-two"}

    refute session_call("203.0.113.23", one).halted
    refute session_call("203.0.113.24", one).halted
    assert session_call("203.0.113.25", one).halted

    refute session_call("203.0.113.26", two).halted
  end

  # Every route in the read scope is an unauthenticated GET with a repo or a
  # did in it and no identifier, which made identifier the wrong param to key
  # on for the whole class.
  test "a read is counted on its repo" do
    params = %{"repo" => "did:plc:alice", "collection" => "app.bsky.feed.post"}

    for address <- ~w(203.0.113.30 203.0.113.31) do
      refute read_call(address, params).halted
    end

    assert read_call("203.0.113.32", params).halted
    refute read_call("203.0.113.33", %{"repo" => "did:plc:bob"}).halted
  end

  test "a read is counted on its did" do
    params = %{"did" => "did:web:carol.test"}

    for address <- ~w(203.0.113.34 203.0.113.35) do
      refute read_call(address, params).halted
    end

    assert read_call("203.0.113.36", params).halted
  end

  test "public getRecord reads of a DID do not consume its write account bucket" do
    did = "did:plc:" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    refute read_call("203.0.113.37", %{"repo" => did}).halted
    refute read_call("203.0.113.38", %{"repo" => did}).halted

    write_conn =
      request("203.0.113.39", did: did)
      |> Plug.call(@write_account_limits)

    refute write_conn.halted

    keys = for {{key, _window}, _count, _window_ms} <- :ets.tab2list(@table), do: key
    digest = digest_for_test(did)

    assert {:account, :read, "repo", digest} in keys
    assert {:account, :write, :did, digest} in keys
  end

  test "split address and account checks keep the tighter remaining count" do
    address_limits = Plug.init(bucket: :split_limit, limit: 2, scope: :address)
    account_limits = Plug.init(bucket: :split_limit, limit: 2, scope: :account)
    did = "did:plc:" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    request("203.0.113.40", did: did) |> Plug.call(address_limits)

    address_conn =
      request("203.0.113.40", did: did)
      |> Plug.call(address_limits)

    assert get_resp_header(address_conn, "ratelimit-remaining") == ["0"]

    account_conn = Plug.call(address_conn, account_limits)
    assert get_resp_header(account_conn, "ratelimit-remaining") == ["0"]
  end

  test "five firehose attempts pass and the sixth is a 429 with rate limit headers" do
    address = "firehose-" <> Base.encode16(:crypto.strong_rand_bytes(8))

    for attempt <- 1..5 do
      conn =
        request(address)
        |> assign(:did, "did:web:#{attempt}")
        |> Plug.call(@firehose_limits)

      refute conn.halted
    end

    conn =
      request(address)
      |> assign(:did, "did:web:sixth")
      |> Plug.call(@firehose_limits)

    assert conn.halted
    assert conn.status == 429
    assert get_resp_header(conn, "ratelimit-limit") == ["5"]
    assert get_resp_header(conn, "ratelimit-remaining") == ["0"]
    assert get_resp_header(conn, "ratelimit-reset") != []
    assert get_resp_header(conn, "retry-after") != []
    assert JSON.decode!(conn.resp_body)["error"] == "RateLimitExceeded"
    refute Plug.call(request(address), @read_limits).halted

    keys = for {{key, _window}, _count, _window_ms} <- :ets.tab2list(@table), do: key
    assert {:address, :firehose, address} in keys
    refute Enum.any?(keys, &match?({:account, :firehose, _digest}, &1))
  end

  test "a configured rate limit function is resolved for each request" do
    key = make_ref()
    Process.put(key, 1)
    limits = Plug.init(bucket: :runtime_limit, limit: fn -> Process.get(key) end, window: 60_000)
    address = "runtime-" <> Base.encode16(:crypto.strong_rand_bytes(8))

    refute Plug.call(request(address), limits).halted

    Process.put(key, 2)
    refute Plug.call(request(address), limits).halted
    assert Plug.call(request(address), limits).status == 429
  end

  test "subscribeRepos has its own pipeline and read routes keep theirs" do
    assert %{pipe_through: [:firehose_limits]} =
             Phoenix.Router.route_info(
               PesqueWeb.Router,
               "GET",
               "/xrpc/com.atproto.sync.subscribeRepos",
               "localhost"
             )

    assert %{pipe_through: [:read_limits]} =
             Phoenix.Router.route_info(
               PesqueWeb.Router,
               "GET",
               "/xrpc/com.atproto.repo.getRecord",
               "localhost"
             )
  end

  test "write routes apply the IP bucket in router and auth before the account bucket in the controller" do
    assert %{
             pipe_through: [:write_limits],
             plug: PesqueWeb.Xrpc.RepoController,
             plug_opts: :create_record
           } =
             Phoenix.Router.route_info(
               PesqueWeb.Router,
               "POST",
               "/xrpc/com.atproto.repo.createRecord",
               "localhost"
             )

    # An unauthenticated write reaches Auth (401) before the post-auth account
    # rate limit, so it does not consume the account's write budget.
    conn =
      Phoenix.ConnTest.build_conn(:post, "/xrpc/com.atproto.repo.createRecord", %{
        "repo" => "did:plc:unauth-write-check"
      })
      |> Elixir.Plug.Conn.put_req_header("x-forwarded-for", "203.0.113.199")
      |> PesqueWeb.Router.call(PesqueWeb.Router.init([]))

    assert conn.status == 401
  end

  # Each param is its own budget, so naming the account a different way does not
  # buy another window's worth of requests on the first.
  test "an identifier and a handle are separate budgets" do
    refute session_call("203.0.113.40", %{"identifier" => "dana@example.com"}).halted
    refute session_call("203.0.113.41", %{"handle" => "erin.test"}).halted
    refute session_call("203.0.113.42", %{"handle" => "erin.test"}).halted
    assert session_call("203.0.113.43", %{"handle" => "erin.test"}).halted
  end

  # The body parser allows megabytes and x-forwarded-for ten kilobytes, and both
  # used to become ETS keys verbatim. What lands in the table has to be a fixed
  # width, so this asserts on the stored keys rather than on how much memory
  # happened to move.
  test "an oversized identifier and header do not land oversized keys" do
    identifier = String.duplicate("a", 1_000_000)
    forwarded = String.duplicate("9", 10_000)

    for address <- ~w(203.0.113.50 203.0.113.51) do
      refute create_account_call(address, %{"identifier" => identifier}, forwarded: forwarded).halted
    end

    # Asserted over the whole table rather than over this test's rows: the
    # table is shared and these run async, and nothing anywhere in it is
    # allowed to hold caller-supplied bytes. A megabyte identifier stored
    # verbatim is a megabyte per request, and this is the assertion that fails.
    assert Enum.all?(:ets.tab2list(@table), &bounded?/1)
  end

  # A digest, not the string: two identifiers that share a prefix are two
  # budgets, so a caller who knows an identifier cannot pad their way into
  # someone else's allowance.
  test "an identifier is keyed on its digest" do
    plain = %{"identifier" => "frank@example.com"}
    padded = %{"identifier" => "frank@example.comXXXX"}

    refute session_call("203.0.113.60", plain).halted
    refute session_call("203.0.113.61", padded).halted
    refute session_call("203.0.113.62", plain).halted
    assert session_call("203.0.113.63", plain).halted
  end

  # The counter is one atomic ETS operation. A read-then-write would let the
  # first hundred of these run concurrently and all answer ok, which no
  # sequential assertion above would catch.
  test "the counter is atomic under concurrency" do
    key = unique()

    results =
      1..200
      |> Task.async_stream(fn _ -> RateLimit.hit(key, 100, 60_000) end, max_concurrency: 50)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 100
    assert Enum.count(results, &match?({:error, _}, &1)) == 100
  end

  defp call(address, opts \\ []) do
    forwarded = Keyword.get(opts, :forwarded, address)
    Plug.call(request(forwarded, opts), @limits)
  end

  # createAccount and the read routes cannot be reached through the router
  # without a limit small enough to be worth asserting on, and the router is
  # not this test's to wire. The plug is the whole of the limiter's behaviour,
  # so the request is built the way those routes build it.
  defp create_account_call(address, params, opts \\ []) do
    Plug.call(post(address, params, opts), @session_limits)
  end

  defp session_call(address, params), do: create_account_call(address, params)

  defp read_call(address, params) do
    Plug.call(get(address, params), @read_limits)
  end

  defp post(address, params, opts) do
    conn(:post, "/", params)
    |> put_req_header("x-forwarded-for", Keyword.get(opts, :forwarded, address))
  end

  defp get(address, params) do
    conn(:get, "/", params)
    |> put_req_header("x-forwarded-for", address)
  end

  defp request(address, opts \\ []) do
    conn(:get, "/")
    |> put_req_header("x-forwarded-for", address)
    |> then(fn conn ->
      case Keyword.get(opts, :did) do
        nil -> conn
        did -> assign(conn, :did, did)
      end
    end)
  end

  defp bounded?(row) do
    {{key, _window}, _count, _window_ms} = row
    key |> :erlang.term_to_binary() |> byte_size() <= 128
  end

  defp unique, do: {__MODULE__, System.unique_integer([:positive])}

  defp put_trusted_proxies(value) do
    previous = Application.get_env(:pesque, :trusted_proxies)

    on_exit(fn ->
      if previous == nil,
        do: Application.delete_env(:pesque, :trusted_proxies),
        else: Application.put_env(:pesque, :trusted_proxies, previous)
    end)

    Application.put_env(:pesque, :trusted_proxies, value)
  end

  defp digest_for_test(value) do
    value
    |> String.slice(0, 320)
    |> then(&:crypto.hash(:sha256, &1))
    |> binary_part(0, 16)
  end
end
