defmodule Pesque.Space.Policy do
  @moduledoc """
  Normalization and authorization for RFC 0016 space policies.

  Policies are published as `com.atproto.space.policy` records. This module
  normalizes policy and member inputs, builds the records published to a
  space's repo, and applies the RFC 0016 dual-perimeter authorization rules.
  """

  @personalspace "com.atproto.personalspace.policy"
  @memberspace "com.atproto.memberspace.policy"
  @managedspace "com.atproto.managedspace.policy"
  @policy_collection "com.atproto.space.policy"
  @member_collection "com.atproto.memberspace.member"

  @did_regex ~r/^did:[a-z]+:[a-zA-Z0-9._:%-]*[a-zA-Z0-9._-]$/

  @type member :: %{did: String.t(), can_read: boolean(), can_write: boolean()}

  @doc "Returns the personal space policy type."
  @spec personalspace_type() :: String.t()
  def personalspace_type, do: @personalspace

  @doc "Returns the member space policy type."
  @spec memberspace_type() :: String.t()
  def memberspace_type, do: @memberspace

  @doc "Returns the managed space policy type."
  @spec managedspace_type() :: String.t()
  def managedspace_type, do: @managedspace

  @doc "Returns the space policy collection NSID."
  @spec policy_collection() :: String.t()
  def policy_collection, do: @policy_collection

  @doc "Returns the member space member collection NSID."
  @spec member_collection() :: String.t()
  def member_collection, do: @member_collection

  @doc "Returns true when the collection carries space policy data."
  @spec policy_collection?(term()) :: boolean()
  def policy_collection?(collection) do
    collection == @policy_collection or collection == @member_collection
  end

  @doc """
  Normalizes a space policy.

  Unknown keys are stripped. The returned policy always contains its `"$type"`.
  """
  @spec normalize(term()) ::
          {:ok, map()} | {:error, :unsupported_policy | :invalid_policy}
  def normalize(%{"$type" => @personalspace}) do
    {:ok, %{"$type" => @personalspace}}
  end

  def normalize(%{"$type" => @memberspace} = policy), do: normalize_memberspace(policy)

  def normalize(%{"$type" => @managedspace} = policy), do: normalize_managedspace(policy)

  def normalize(%{"$type" => type}) when is_binary(type), do: {:error, :unsupported_policy}

  def normalize(_policy), do: {:error, :invalid_policy}

  @doc "Returns the policy type."
  @spec type(map()) :: String.t() | nil
  def type(policy), do: Map.get(policy, "$type")

  @doc "Returns the policy's allowed OAuth client IDs, if restricted."
  @spec allowed_apps(map()) :: [String.t()] | nil
  def allowed_apps(policy), do: Map.get(policy, "allowedApps")

  @doc "Returns true when the policy publishes its policy record."
  @spec publish_policy?(map()) :: boolean()
  def publish_policy?(policy), do: Map.get(policy, "publishPolicy") == true

  @doc "Returns true when the member space policy publishes its member list."
  @spec publish_members?(map()) :: boolean()
  def publish_members?(policy) do
    memberspace?(policy) and Map.get(policy, "publishMembers") == true
  end

  @doc "Returns true when the policy is a member space policy."
  @spec memberspace?(map()) :: boolean()
  def memberspace?(policy), do: Map.get(policy, "$type") == @memberspace

  @doc """
  Normalizes member entries.

  Entries are deduplicated by DID using last-entry-wins semantics. Invalid
  input fails the entire operation.
  """
  @spec normalize_members(term()) :: {:ok, [member()]} | {:error, :invalid_members}
  def normalize_members(members) when is_list(members) do
    with {:ok, entries} <- normalize_member_entries(members) do
      {:ok, dedupe_members(entries)}
    end
  end

  def normalize_members(_members), do: {:error, :invalid_members}

  @doc "Builds a published space policy record."
  @spec policy_record(map()) :: map()
  def policy_record(policy) do
    %{"$type" => @policy_collection, "policy" => policy}
  end

  @doc "Builds a published member space member record."
  @spec member_record(boolean(), boolean()) :: map()
  def member_record(can_read, can_write) do
    %{"$type" => @member_collection, "read" => !!can_read, "write" => !!can_write}
  end

  @doc """
  Returns whether an OAuth client is allowed by the policy.

  A policy with no `"allowedApps"` restriction allows every client.
  """
  @spec app_authorized?(map(), String.t() | nil) :: boolean()
  def app_authorized?(policy, client_id) do
    case Map.get(policy, "allowedApps") do
      nil -> true
      allowed when is_list(allowed) -> is_binary(client_id) and client_id in allowed
      _other -> false
    end
  end

  @doc """
  Authorizes a repo actor for read or write access under a space policy.

  The space authority is always authorized. Member space access checks the
  resolved member and falls back to public write access only for non-members.
  Managed space access delegates to the configured managed space checker.
  """
  @spec authorize_repo(map(), String.t() | nil, String.t() | nil, :read | :write, keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def authorize_repo(policy, space_did, actor_did, access, opts \\ []) do
    cond do
      is_binary(actor_did) and actor_did == space_did ->
        {:ok, true}

      type(policy) == @personalspace ->
        {:ok, false}

      memberspace?(policy) ->
        authorize_memberspace(policy, actor_did, access, opts)

      type(policy) == @managedspace ->
        authorize_managedspace(policy, space_did, actor_did, access, opts)

      true ->
        {:ok, false}
    end
  end

  @doc """
  Authorizes read access using the RFC 0016 account and app perimeters.

  A failed repo authorization is reported as `:space_not_found` so callers do
  not expose an existence oracle.
  """
  @spec authorize_read(map(), String.t() | nil, String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def authorize_read(policy, space_did, actor_did, opts \\ []) do
    case authorize_repo(policy, space_did, actor_did, :read, opts) do
      {:ok, false} ->
        {:error, :space_not_found}

      {:error, reason} ->
        {:error, reason}

      {:ok, true} ->
        bypass_app_check? =
          is_binary(actor_did) and actor_did == space_did and
            Keyword.get(opts, :bypass_app_check_for_authority, false) == true

        if bypass_app_check? or app_authorized?(policy, Keyword.get(opts, :client_id)) do
          :ok
        else
          {:error, :app_not_authorized}
        end
    end
  end

  @doc "Authorizes write access under a space policy."
  @spec authorize_write(map(), String.t() | nil, String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def authorize_write(policy, space_did, actor_did, opts \\ []) do
    case authorize_repo(policy, space_did, actor_did, :write, opts) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, :not_authorized}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_memberspace(policy) do
    with {:ok, public_read} <- boolean_field(policy, "publicRead"),
         {:ok, public_write} <- boolean_field(policy, "publicWrite"),
         {:ok, publish_policy} <- boolean_field(policy, "publishPolicy"),
         {:ok, publish_members} <- boolean_field(policy, "publishMembers"),
         {:ok, allowed_apps} <- allowed_apps_field(policy) do
      normalized = %{
        "$type" => @memberspace,
        "publicRead" => public_read,
        "publicWrite" => public_write,
        "publishPolicy" => publish_policy,
        "publishMembers" => publish_members
      }

      normalized =
        case allowed_apps do
          :omitted -> normalized
          apps -> Map.put(normalized, "allowedApps", apps)
        end

      {:ok, normalized}
    end
  end

  defp normalize_managedspace(policy) do
    managing_app = Map.get(policy, "managingApp")

    with :ok <- validate_managing_app(managing_app),
         {:ok, publish_policy} <- boolean_field(policy, "publishPolicy") do
      {:ok,
       %{
         "$type" => @managedspace,
         "managingApp" => managing_app,
         "publishPolicy" => publish_policy
       }}
    end
  end

  defp boolean_field(policy, key) do
    case Map.get(policy, key) do
      nil -> {:ok, false}
      value when is_boolean(value) -> {:ok, value}
      _other -> {:error, :invalid_policy}
    end
  end

  defp allowed_apps_field(policy) do
    case Map.get(policy, "allowedApps") do
      nil ->
        {:ok, :omitted}

      apps when is_list(apps) ->
        if Enum.all?(apps, &(is_binary(&1) and &1 != "")) do
          {:ok, Enum.uniq(apps)}
        else
          {:error, :invalid_policy}
        end

      _other ->
        {:error, :invalid_policy}
    end
  end

  defp validate_managing_app(app) when is_binary(app) do
    case String.split(app, "#", parts: 2) do
      [did, service_id] when did != "" and service_id != "" ->
        if String.starts_with?(did, "did:") do
          :ok
        else
          {:error, :invalid_policy}
        end

      _parts ->
        {:error, :invalid_policy}
    end
  end

  defp validate_managing_app(_app), do: {:error, :invalid_policy}

  defp normalize_member_entries(members) do
    members
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case entry do
        %{"did" => did, "read" => read, "write" => write}
        when is_binary(did) and is_boolean(read) and is_boolean(write) ->
          if valid_did?(did) do
            member = %{did: did, can_read: read, can_write: write}
            {:cont, {:ok, [member | acc]}}
          else
            {:halt, {:error, :invalid_members}}
          end

        _entry ->
          {:halt, {:error, :invalid_members}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, _reason} = error -> error
    end
  end

  defp dedupe_members(members) do
    members
    |> Enum.reverse()
    |> Enum.uniq_by(& &1.did)
    |> Enum.reverse()
  end

  defp valid_did?(did) do
    is_binary(did) and byte_size(did) <= 2048 and String.starts_with?(did, "did:") and
      Regex.match?(@did_regex, did)
  end

  defp authorize_memberspace(policy, actor_did, access, opts) do
    if access == :read and Map.get(policy, "publicRead") == true do
      {:ok, true}
    else
      authorize_memberspace_member(policy, actor_did, access, opts)
    end
  end

  defp authorize_memberspace_member(_policy, actor_did, _access, _opts)
       when not is_binary(actor_did) do
    {:ok, false}
  end

  defp authorize_memberspace_member(_policy, actor_did, :read, opts) do
    member = resolve_member(actor_did, opts)
    {:ok, match?(%{can_read: true}, member)}
  end

  defp authorize_memberspace_member(policy, actor_did, :write, opts) do
    case resolve_member(actor_did, opts) do
      nil -> {:ok, Map.get(policy, "publicWrite") == true}
      member -> {:ok, match?(%{can_write: true}, member)}
    end
  end

  defp authorize_memberspace_member(_policy, _actor_did, _access, _opts), do: {:ok, false}

  defp resolve_member(actor_did, opts) do
    cond do
      Keyword.has_key?(opts, :member) ->
        Keyword.get(opts, :member)

      is_binary(actor_did) ->
        case Keyword.get(opts, :member_lookup) do
          lookup when is_function(lookup, 1) -> lookup.(actor_did)
          _other -> nil
        end

      true ->
        nil
    end
  end

  defp authorize_managedspace(policy, space_did, actor_did, access, opts) do
    checker =
      Keyword.get(opts, :managed_checker) ||
        Application.get_env(:pesque, :managed_space_checker)

    case checker do
      nil ->
        {:error, :upstream_failure}

      checker when is_function(checker, 1) ->
        params = %{
          space: Keyword.get(opts, :space_uri, space_did),
          managing_app: Map.get(policy, "managingApp"),
          repo: actor_did,
          client_id: Keyword.get(opts, :client_id)
        }

        case checker.(params) do
          {:ok, %{read: read, write: write}} ->
            {:ok, if(access == :read, do: !!read, else: !!write)}

          {:error, _reason} ->
            {:error, :upstream_failure}

          _other ->
            {:error, :upstream_failure}
        end

      _other ->
        {:error, :upstream_failure}
    end
  end
end
