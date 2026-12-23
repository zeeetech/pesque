defmodule Pesque.Space.NotifierTest do
  use Pesque.DataCase, async: false

  alias Pesque.Repo
  alias Pesque.Space.Notifier
  alias Pesque.Space.Store

  defmodule HTTPClient do
    def request(uri, method, headers, body, opts) do
      send(self(), {:http_request, uri, method, headers, body, opts})
      Process.get(:space_http_response, {:ok, 200, [], "{}"})
    end
  end

  setup do
    Repo.query!("DELETE FROM space_notifications", [])
    :ok
  end

  describe "backoff_seconds/3" do
    test "notifyRepoUpdate uses exponential backoff capped at one hour" do
      assert Notifier.backoff_seconds("notifyRepoUpdate", 1, false) == 60
      assert Notifier.backoff_seconds("notifyRepoUpdate", 2, false) == 120
      assert Notifier.backoff_seconds("notifyRepoUpdate", 3, false) == 240
      assert Notifier.backoff_seconds("notifyRepoUpdate", 4, false) == 480
      assert Notifier.backoff_seconds("notifyRepoUpdate", 6, false) == 1_920
      assert Notifier.backoff_seconds("notifyRepoUpdate", 7, false) == 3_600
      assert Notifier.backoff_seconds("notifyRepoUpdate", 20, false) == 3_600
    end

    test "other endpoints use the stepped critical schedule" do
      expected = [60, 600, 3_600, 21_600, 43_200]

      for {delay, attempt} <- Enum.with_index(expected, 1) do
        assert Notifier.backoff_seconds("notifySpaceUpdate", attempt, false) == delay
        assert Notifier.backoff_seconds("confirmRegistration", attempt, false) == delay
        assert Notifier.backoff_seconds("notifyCredentialsRevoked", attempt, false) == delay
      end

      assert Notifier.backoff_seconds("notifySpaceUpdate", 6, false) == 43_200
      assert Notifier.backoff_seconds("unknownEndpoint", 100, false) == 43_200
    end

    test "jittered delays stay inside the bounded spread" do
      for endpoint <- ["notifyRepoUpdate", "notifySpaceUpdate"], attempt <- 1..10 do
        base = Notifier.backoff_seconds(endpoint, attempt, false)
        spread = max(div(base, 5), 1)
        jittered = Notifier.backoff_seconds(endpoint, attempt, true)

        assert is_integer(jittered)
        assert jittered >= max(1, base - spread)
        assert jittered <= base + spread
      end
    end
  end

  describe "max_age_seconds/1" do
    test "returns the RFC 0016 retention windows" do
      assert Notifier.max_age_seconds("notifyRepoUpdate") == 86_400
      assert Notifier.max_age_seconds("notifySpaceUpdate") == 259_200
      assert Notifier.max_age_seconds("confirmRegistration") == 259_200
      assert Notifier.max_age_seconds("notifyCredentialsRevoked") == 259_200
    end
  end

  describe "drain_once/1" do
    test "local targets dispatch without HTTP and delete delivered rows" do
      now = now()
      payload = %{"repo" => "did:plc:repo123"}
      {:ok, notification} = enqueue("local", "notifyRepoUpdate", payload, now)

      result =
        Notifier.drain_once(
          now: now,
          http_client: HTTPClient,
          local_dispatcher: fn endpoint, payload ->
            send(self(), {:local_dispatch, endpoint, payload})
            :ok
          end
        )

      assert result == %{delivered: 1, rescheduled: 0, dropped: 0}
      assert_received {:local_dispatch, "notifyRepoUpdate", ^payload}
      refute_received {:http_request, _, _, _, _, _}
      assert fetch(notification.id) == nil
    end

    test "a remote HTTP 200 delivers and deletes the row" do
      now = now()
      payload = %{"repo" => "did:plc:repo123"}
      Process.put(:space_http_response, {:ok, 200, %{}, "{}"})
      {:ok, notification} = enqueue("https://remote.example", "notifyRepoUpdate", payload, now)

      result = Notifier.drain_once(now: now, http_client: HTTPClient)

      assert result == %{delivered: 1, rescheduled: 0, dropped: 0}

      assert_received {:http_request, %URI{} = uri, :post, headers, body, opts}

      assert uri.host == "remote.example"
      assert uri.path == "/xrpc/com.atproto.space.notifyRepoUpdate"
      assert {"content-type", "application/json"} in headers
      assert {"accept", "application/json"} in headers
      assert JSON.decode!(body) == payload
      assert opts == [timeout: 5_000]
      assert fetch(notification.id) == nil
    end

    test "retryable HTTP statuses and transport errors reschedule with attempts and last_error" do
      now = now()

      responses = [
        {{:ok, 500, %{}, "boom"}, "500"},
        {{:ok, 429, %{}, "slow down"}, "429"},
        {{:error, :timeout}, ":timeout"}
      ]

      for {response, expected_error} <- responses do
        Process.put(:space_http_response, response)
        {:ok, notification} = enqueue("https://remote.example", "notifyRepoUpdate", %{}, now)

        result = Notifier.drain_once(now: now, http_client: HTTPClient, jitter: false)

        assert result == %{delivered: 0, rescheduled: 1, dropped: 0}
        assert_received {:http_request, _, _, _, _, _}

        row = fetch(notification.id)
        assert row.attempts == 1
        assert row.last_error =~ expected_error
        assert row.next_at == DateTime.to_iso8601(DateTime.add(now, 60, :second))
      end
    end

    test "a permanent HTTP 400 drops the row without rescheduling" do
      now = now()
      Process.put(:space_http_response, {:ok, 400, %{}, "bad request"})
      {:ok, notification} = enqueue("https://remote.example", "notifyRepoUpdate", %{}, now)

      result = Notifier.drain_once(now: now, http_client: HTTPClient)

      assert result == %{delivered: 0, rescheduled: 0, dropped: 1}
      assert_received {:http_request, _, _, _, _, _}
      assert fetch(notification.id) == nil
    end

    test "a notification older than max_age_seconds is dropped without delivery" do
      base = DateTime.utc_now()
      payload = %{"repo" => "did:plc:repo123"}
      {:ok, notification} = enqueue("https://remote.example", "notifyRepoUpdate", payload, base)
      now = DateTime.add(base, 90_000, :second)

      result =
        Notifier.drain_once(
          now: now,
          http_client: HTTPClient,
          local_dispatcher: fn _endpoint, _payload ->
            send(self(), :unexpected_local_dispatch)
            :ok
          end
        )

      assert result == %{delivered: 0, rescheduled: 0, dropped: 1}
      refute_received {:http_request, _, _, _, _, _}
      refute_received :unexpected_local_dispatch
      assert fetch(notification.id) == nil
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp enqueue(target_pds, endpoint, payload, now) do
    Store.enqueue_notification(target_pds, endpoint, payload, next_at: DateTime.to_iso8601(now))
  end

  defp fetch(id) do
    case Repo.query!(
           "SELECT attempts, next_at, last_error FROM space_notifications WHERE id = ?1",
           [id]
         ) do
      %{rows: [[attempts, next_at, last_error]]} ->
        %{attempts: attempts, next_at: next_at, last_error: last_error}

      %{rows: []} ->
        nil
    end
  end
end
