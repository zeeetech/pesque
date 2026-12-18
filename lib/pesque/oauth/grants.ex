defmodule Pesque.OAuth.Grants do
  @moduledoc """
  The permission grants a token carries, and the queries the auth plug asks
  of them.

  Grants are computed from the token's scope string, one grant per scope, and
  read leniently: a scope that no longer parses contributes nothing rather
  than failing the token, the same philosophy that lets a token issued before
  a scope was dropped keep verifying and keep answering requests.

  The three tiers that cut across the per-resource coverage question live
  here as queries of their own: the email field in getSession, the locally
  served preferences endpoints, and account management.
  """

  alias Pesque.OAuth.Permission

  @preferences %{
    get: "app.bsky.actor.getPreferences",
    put: "app.bsky.actor.putPreferences"
  }

  @doc """
  The grants a scope string carries.

  `atproto` is strictly the profile marker and identity/login scope the atproto
  OAuth profile requires in the string. It confers no resource grants on its
  own and is always filtered out here, so a bare `atproto` token can do only
  what any valid token can do, and a consent-page uncheck can narrow a request
  all the way back to login. Full account access is the internal `full_access`
  grant carried only by the account-password session scope.
  """
  @spec parse(binary() | nil) :: [Permission.t()]
  def parse(scope) when is_binary(scope) do
    for scope <- scope |> String.split(" ", trim: true) |> Enum.uniq(),
        grant <- grant_of(scope),
        grant.resource != :atproto do
      grant
    end
  end

  def parse(_scope), do: []

  @doc """
  The grants a legacy session token carries, decided by its scope claim.

  com.atproto.access is the account password's full access, represented by the
  internal `full_access` grant. com.atproto.appPassPrivileged is the transition
  tiers (generic, chat and email), and com.atproto.appPass is
  transition:generic, which the oauth spec defines as the app-password
  authorization level: records, blobs, preferences and non-chat rpc. Neither
  app-password tier reaches account management or identity changes. Anything
  else (a scope this server never issued) contributes nothing, the same
  leniency parse/1 gives an OAuth token.
  """
  @spec from_session_scope(binary() | nil) :: [Permission.t()]
  def from_session_scope("com.atproto.access"), do: [%Permission{resource: :full_access}]

  def from_session_scope("com.atproto.appPassPrivileged") do
    [
      %Permission{resource: :transition_generic},
      %Permission{resource: :transition_chat},
      %Permission{resource: :transition_email}
    ]
  end

  def from_session_scope("com.atproto.appPass"), do: [%Permission{resource: :transition_generic}]
  def from_session_scope(_other), do: []

  defp grant_of(scope) do
    case Permission.parse_scope(scope) do
      # An include rides as its own grant and covers nothing directly
      # (Permission.covers?/2 says so); wherever expansion runs, it is
      # replaced by the concrete permissions the set stands for.
      {:ok, grant} -> [grant]
      {:error, _reason} -> []
    end
  end

  @doc "Whether any grant covers the required permission."
  @spec permits?([Permission.t()], Permission.t()) :: boolean()
  def permits?(grants, required), do: Enum.any?(grants, &Permission.covers?(&1, required))

  @doc """
  Whether the token holder may see the account email, which getSession
  includes only for a grant that names it.
  """
  @spec email_visible?([Permission.t()]) :: boolean()
  def email_visible?(grants) do
    Enum.any?(grants, fn
      %Permission{resource: :full_access} -> true
      %Permission{resource: :transition_email} -> true
      %Permission{resource: :account, attr: :email} -> true
      _other -> false
    end)
  end

  @doc """
  Whether the token may read or write the locally stored preferences.

  pesque serves these itself, where the ecosystem's permission sets model
  them as appview rpc calls, so a transitional grant or an rpc permission
  naming the method answers yes. The audience is ignored because the call
  never leaves this server.
  """
  @spec preferences?([Permission.t()], :get | :put) :: boolean()
  def preferences?(grants, verb) when verb in [:get, :put] do
    method = Map.fetch!(@preferences, verb)

    Enum.any?(grants, fn
      %Permission{resource: :full_access} -> true
      %Permission{resource: :transition_generic} -> true
      %Permission{resource: :rpc, lxm: lxms} -> method in lxms
      _other -> false
    end)
  end
end
