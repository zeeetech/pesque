defmodule Pesque.Mailer do
  @moduledoc """
  The Swoosh mailer.

  The adapter and relay come from `Pesque.Config`: the test environment uses
  `Swoosh.Adapters.Test`, while an SMTP deployment gets the configured relay.
  """

  use Swoosh.Mailer, otp_app: :pesque
end
