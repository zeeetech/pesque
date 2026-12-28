defmodule Pesque.Mail do
  @moduledoc """
  Plain-text email for the account codes that reach the account holder.

  Every message carries the same 15-minute lifetime as the code in the
  `account_tokens` row. The subject names the flow so a mailbox can be scanned
  without opening the message; the body carries the code and the expiry.
  """

  import Swoosh.Email

  alias Pesque.Accounts.User

  @ttl_minutes 15

  @doc """
  Builds the message for `purpose` addressed to the account's own email.

  The from address is the configured `email_from`; a deployment that only logs
  codes still gets a well-formed sender derived from the public hostname.
  """
  @spec token_email(User.t(), atom(), String.t(), DateTime.t()) :: Swoosh.Email.t()
  def token_email(%User{email: email} = user, purpose, token, expires_at)
      when is_binary(token) do
    new()
    |> to({email, email})
    |> from(from_address())
    |> subject(subject(purpose))
    |> text_body(text_body(purpose, user, token, expires_at))
  end

  defp from_address do
    case Application.get_env(:pesque, :email_from) do
      address when is_binary(address) and address != "" -> address
      _missing -> "noreply@#{Pesque.hostname()}"
    end
  end

  defp subject(:email), do: "Email confirmation code"
  defp subject(:reset_password), do: "Password reset code"
  defp subject(:account_delete), do: "Account deletion code"
  defp subject(_purpose), do: "Your Pesque code"

  defp text_body(:email, %User{} = user, token, expires_at) do
    """
    Hello #{user.handle},

    Your email confirmation code is #{token}.

    Enter it in your AT Protocol client to confirm #{user.email}. The code expires
    in #{@ttl_minutes} minutes (#{DateTime.to_iso8601(expires_at)} UTC).
    """
  end

  defp text_body(:reset_password, %User{} = user, token, expires_at) do
    """
    Hello #{user.handle},

    Your password reset code is #{token}.

    Enter it in your AT Protocol client to choose a new password. The code expires
    in #{@ttl_minutes} minutes (#{DateTime.to_iso8601(expires_at)} UTC).

    If you did not ask for a reset, you can ignore this message.
    """
  end

  defp text_body(:account_delete, %User{} = user, token, expires_at) do
    """
    Hello #{user.handle},

    Your account deletion code is #{token}.

    Enter it in your AT Protocol client to delete this account. The code expires
    in #{@ttl_minutes} minutes (#{DateTime.to_iso8601(expires_at)} UTC).

    If you did not ask to delete the account, you can ignore this message.
    """
  end

  defp text_body(_purpose, %User{} = user, token, expires_at) do
    """
    Hello #{user.handle},

    Your Pesque code is #{token}.

    The code expires in #{@ttl_minutes} minutes (#{DateTime.to_iso8601(expires_at)} UTC).
    """
  end
end
