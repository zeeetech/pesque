defmodule Pesque.MailTest do
  use PesqueWeb.ConnCase, async: false

  import Swoosh.TestAssertions

  alias Pesque.Accounts
  alias Pesque.Mail

  defmodule RejectingAdapter do
    @behaviour Swoosh.Adapter

    @impl true
    def deliver(_email, _config), do: {:error, :relay_unavailable}

    @impl true
    def validate_config(_config), do: :ok
  end

  setup do
    clear_email_rate_limits()
    previous = Application.get_env(:pesque, :email_delivery, :log)
    Application.put_env(:pesque, :email_delivery, :smtp)
    on_exit(fn -> Application.put_env(:pesque, :email_delivery, previous) end)
    :ok
  end

  test "token mail goes to the account and contains the code and expiry" do
    user = insert_account("mail")
    expires_at = DateTime.add(DateTime.utc_now(), 900, :second)

    email = Mail.token_email(user, :email, "ABCDE-FGHJK", expires_at)

    assert email.to == [{user.email, user.email}]
    assert email.text_body =~ "ABCDE-FGHJK"
    assert email.text_body =~ "15 minutes"
    assert email.subject =~ "confirmation"
  end

  test "SMTP mode delivers email and reset tokens without logging their values" do
    user = insert_account("delivery")

    output =
      ExUnit.CaptureLog.capture_log([metadata: [:token]], fn ->
        assert {:ok, _issued} = Accounts.request_email_confirmation(user)
        assert {:ok, _issued} = Accounts.request_password_reset(user)
      end)

    assert_email_sent(fn email ->
      assert email.to == [{user.email, user.email}]
      assert email.text_body =~ ~r/[A-Z2-7]{5}-[A-Z2-7]{5}/
    end)

    assert_email_sent(fn email ->
      assert email.to == [{user.email, user.email}]
      assert email.subject =~ "reset"
    end)

    refute output =~ "token="
    refute Regex.match?(~r/[A-Z2-7]{5}-[A-Z2-7]{5}/, output)
  end

  test "authenticated requests report SMTP failure without exposing the token" do
    reject_mail()
    user = insert_account("failure")

    conn =
      xrpc_post(
        "/xrpc/com.atproto.server.requestEmailConfirmation",
        %{},
        token(user)
      )

    assert conn.status == 502
    assert JSON.decode!(conn.resp_body)["error"] == "EmailNotSent"
    refute conn.resp_body =~ ~r/[A-Z2-7]{5}-[A-Z2-7]{5}/
  end

  test "anonymous reset has the same response for delivery failure and unknown email" do
    reject_mail()
    user = insert_account("anonymous")

    known =
      xrpc_post(
        "/xrpc/com.atproto.server.requestPasswordReset",
        %{"email" => user.email},
        nil
      )

    clear_email_rate_limits()

    unknown =
      xrpc_post(
        "/xrpc/com.atproto.server.requestPasswordReset",
        %{"email" => "nobody@localhost"},
        nil
      )

    assert known.status == 200
    assert unknown.status == 200
    assert known.resp_body == unknown.resp_body
  end

  defp reject_mail do
    previous = Application.fetch_env(:pesque, Pesque.Mailer)
    Application.put_env(:pesque, Pesque.Mailer, adapter: RejectingAdapter)

    on_exit(fn ->
      case previous do
        {:ok, config} -> Application.put_env(:pesque, Pesque.Mailer, config)
        :error -> Application.delete_env(:pesque, Pesque.Mailer)
      end
    end)
  end

  defp clear_email_rate_limits do
    for {{bucket_key, _window} = key, _count, _window_ms} <-
          :ets.tab2list(:pesque_rate_limit),
        elem(bucket_key, 1) in [:email_delivery, :email_cooldown] do
      :ets.delete(:pesque_rate_limit, key)
    end
  end
end
