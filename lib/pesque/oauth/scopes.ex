defmodule Pesque.OAuth.Scopes do
  @moduledoc """
  The scopes this server grants, and the only way to ask for one.

  `atproto` is not optional and is what tells a client the response is an
  atproto OAuth profile one. `transition:generic` is the app-password
  equivalent: records, blobs and preferences, but no account management, no
  email and no DMs. `transition:chat.bsky` adds the DMs back and depends on
  the generic grant; `transition:email` is the email address alone. Granular
  permission strings (`repo:...`, `rpc:...`, `blob:...`, `account:...`,
  `identity:...`) are accepted in their own right: what they grant is
  decided at request time by `Pesque.OAuth.Permission` and
  `Pesque.OAuth.Grants`.

  `include:` names a permission set, and the set is resolved here, at the
  door: an `include:` of a set this server can resolve (its own lexicons, or
  the configured aggregator) is accepted, and one it cannot is refused with
  the NSID named, because a token for a set nobody can read is a promise
  nothing can keep.

  Following OAuth 2.1 §1.4.1 and `@atproto/oauth-provider`, scopes this server
  does not recognize or implement are filtered out rather than rejecting the
  whole authorization request. The token response always includes the actual
  granted `scope`, so clients know which permissions were accepted and never
  receive a token promising a scope this server cannot enforce.
  """

  alias Pesque.OAuth.Permission
  alias Pesque.OAuth.PermissionSets

  @supported ~w(atproto transition:generic transition:chat.bsky transition:email)

  @doc "The scopes named in `scopes_supported`."
  def supported, do: @supported

  @doc """
  Validates a space-separated scope parameter.

  Answers `{:ok, scopes}` with the normalized, deduplicated space-separated
  string of recognized scopes, or `{:error, reason}`. Unrecognized or
  unsupported scopes (such as future resource types) are dropped per OAuth 2.1
  §1.4.1. `atproto` must remain after filtering, `openid` is always refused,
  `transition:chat.bsky` still requires `transition:generic`, and a valid
  `include:` whose permission set cannot be resolved is refused as
  `{:unresolved_permission_set, nsid}`.
  """
  def validate(nil), do: {:error, :missing_scope}

  def validate(scope) when is_binary(scope) do
    scopes = scope |> String.split(" ", trim: true) |> Enum.uniq()

    cond do
      scopes == [] ->
        {:error, :missing_scope}

      # openid is checked before anything is parsed: it is a real scope that
      # simply does not go with atproto, and answering "this server does not
      # grant openid" would read as though openid were an unknown permission
      # rather than a profile this server refuses to mix in.
      "openid" in scopes ->
        {:error, :openid_not_supported}

      true ->
        case filter_scopes(scopes) do
          {:ok, kept} -> finish(kept)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  def validate(_scope), do: {:error, :missing_scope}

  # Recognized scopes are kept in order; unrecognized or unsupported scopes are
  # dropped rather than failing the request (OAuth 2.1 §1.4.1). A syntactically
  # valid `include:<nsid>` whose set cannot be resolved still fails the request,
  # because a broken lexicon resolution is a real dependency error rather than
  # an unknown future scope resource.
  defp filter_scopes(scopes) do
    scopes
    |> Enum.reduce_while({:ok, []}, fn scope, {:ok, kept} ->
      case Permission.parse_scope(scope) do
        {:ok, %Permission{resource: :include, nsid: nsid}} ->
          case PermissionSets.resolve(nsid) do
            {:ok, _document} -> {:cont, {:ok, [scope | kept]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        {:ok, _permission} ->
          {:cont, {:ok, [scope | kept]}}

        {:error, _reason} ->
          {:cont, {:ok, kept}}
      end
    end)
    |> case do
      {:ok, kept} -> {:ok, Enum.reverse(kept)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp finish(scopes) do
    cond do
      "atproto" not in scopes ->
        {:error, :missing_atproto_scope}

      # Granted-and-inert is the outcome the moduledoc refuses: the dependency
      # between the chat scope and the generic one is enforced at the door.
      "transition:chat.bsky" in scopes and "transition:generic" not in scopes ->
        {:error, :chat_requires_generic}

      true ->
        {:ok, Enum.join(scopes, " ")}
    end
  end
end
