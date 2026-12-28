defmodule Pesque.Accounts.Delivery do
  @moduledoc """
  Where an issued account code goes: the operator's log or the configured SMTP
  relay.

  Logging is the default because a self-hosted PDS is usually run by the account
  holder. SMTP is opt-in through `email_delivery = smtp`. Either path returns
  the issued map unchanged on success, so the caller can keep its existing
  response and storage behavior.
  """

  require Logger

  alias Pesque.Accounts.User
  alias Pesque.Mail
  alias Pesque.Mailer

  @type issued :: %{token: String.t(), expires_at: DateTime.t()}

  @doc """
  Delivers the code `issued` for `purpose` to `user`.

  A failed SMTP delivery is collapsed to `{:error, :email_not_sent}`: the
  caller only needs to know the code did not reach the account holder. No
  delivery path writes the token to a log except the explicit `:log` mode with
  `log_tokens` enabled.
  """
  @spec deliver(User.t(), atom(), issued()) :: {:ok, issued()} | {:error, :email_not_sent}
  def deliver(%User{} = user, purpose, %{token: token, expires_at: expires_at} = issued)
      when is_binary(token) do
    case Application.get_env(:pesque, :email_delivery, :log) do
      :smtp -> deliver_smtp(user, purpose, token, expires_at, issued)
      _log -> deliver_log(user, purpose, token, issued)
    end
  end

  defp deliver_smtp(user, purpose, token, expires_at, issued) do
    email = Mail.token_email(user, purpose, token, expires_at)

    case Mailer.deliver(email) do
      {:ok, _result} ->
        Logger.info(delivered_message(purpose), did: user.did, purpose: purpose)
        {:ok, issued}

      {:error, reason} ->
        Logger.error("email delivery failed",
          did: user.did,
          purpose: purpose,
          reason: inspect(reason)
        )

        {:error, :email_not_sent}
    end
  end

  defp deliver_log(user, purpose, token, issued) do
    metadata =
      if Application.get_env(:pesque, :log_tokens, false) do
        [did: user.did, token: token]
      else
        [did: user.did]
      end

    Logger.info(log_message(purpose), metadata)
    {:ok, issued}
  end

  defp log_message(:email), do: "email token issued"
  defp log_message(:reset_password), do: "password reset token issued"
  defp log_message(:account_delete), do: "account deletion token issued"
  defp log_message(:plc_operation), do: "plc operation token issued"
  defp log_message(_purpose), do: "account token issued"

  defp delivered_message(:email), do: "email token delivered"
  defp delivered_message(:reset_password), do: "password reset token delivered"
  defp delivered_message(:account_delete), do: "account deletion token delivered"
  defp delivered_message(:plc_operation), do: "plc operation token delivered"
  defp delivered_message(_purpose), do: "account token delivered"
end
