defmodule Pesque.OAuth.Permission.Format do
  @moduledoc """
  Human-readable descriptions for permissions shown on the consent page.
  """

  alias Pesque.OAuth.Permission

  @doc "One human sentence for the consent page, per permission."
  @spec describe(Permission.t()) :: String.t()
  def describe(%Permission{resource: :atproto}),
    do: "Confirms this app uses the atproto OAuth profile"

  def describe(%Permission{resource: :transition_generic}),
    do:
      "Reads and writes your records, uploads media, calls other services in your name and " <>
        "uses your preferences. This is a broad compatibility grant: it does not include " <>
        "account management, your email address or direct messages"

  def describe(%Permission{resource: :transition_chat}),
    do:
      "Calls the direct message (chat.bsky) API in your name. " <>
        "Needs the generic compatibility grant"

  def describe(%Permission{resource: :transition_email}), do: "Sees your email address"

  def describe(%Permission{resource: :repo, collection: collections, action: actions}) do
    "#{verb_list(actions || [:create, :update, :delete])} records in #{Enum.join(collections, ", ")}"
  end

  def describe(%Permission{resource: :rpc, lxm: lxms, aud: aud}),
    do: "Calls #{Enum.join(lxms, ", ")} in your name#{aud_clause(aud)}"

  def describe(%Permission{resource: :blob, accept: patterns}),
    do: "Uploads media of type #{Enum.join(patterns, ", ")}"

  def describe(%Permission{resource: :account, attr: :email, action: :manage}),
    do: "Sees and changes your email address"

  def describe(%Permission{resource: :account, attr: :email}), do: "Sees your email address"

  def describe(%Permission{resource: :account, attr: :repo, action: :manage}),
    do: "Replaces your whole repository with an uploaded file"

  def describe(%Permission{resource: :account, attr: :repo}),
    do: "Reads your repository status (import needs the manage action)"

  def describe(%Permission{resource: :account, attr: :status, action: :manage}),
    do: "Deactivates or reactivates your account"

  def describe(%Permission{resource: :account, attr: :status}),
    do: "Reads your account hosting status"

  def describe(%Permission{resource: :identity, attr: :handle}), do: "Changes your handle"

  def describe(%Permission{resource: :identity, attr: :*}),
    do: "Changes your handle and your DID document"

  def describe(%Permission{resource: :include, nsid: nsid, aud: aud}),
    do: "Grants the permissions in the #{nsid} set#{aud_clause(aud)}"

  def describe(%Permission{resource: :space} = permission) do
    target = space_target(permission)
    summary = space_summary(permission)

    if permission.space_type == "*" and permission.authority == "*" do
      "Warning: broad access to all spaces of any type on any account (#{summary})"
    else
      "Access #{target} (#{summary})"
    end
  end

  defp aud_clause("*"), do: " on any service"
  defp aud_clause(nil), do: ""
  defp aud_clause(aud), do: " on " <> aud

  defp space_target(%Permission{space_type: type, authority: authority, skey: skey}) do
    type_label = if type == "*", do: "any space type", else: "#{type} spaces"

    auth_label =
      case authority do
        auth when auth in [nil, "self"] -> ""
        "*" -> " on any account"
        did -> " owned by #{did}"
      end

    skey_label =
      case skey do
        skey when skey in [nil, "*"] -> ""
        skey -> " (key #{skey})"
      end

    type_label <> auth_label <> skey_label
  end

  defp space_summary(%Permission{} = permission) do
    actions = permission.action || [:read, :create, :update, :delete]
    collections = permission.collection || []
    manages = permission.manage || []

    record_capabilities =
      actions
      |> Enum.map_join(", ", &space_action_label/1)
      |> space_collection_clause(actions, collections)

    manage_capabilities =
      if manages == [] do
        ""
      else
        "manage (#{Enum.map_join(manages, ", ", &Atom.to_string/1)})"
      end

    [record_capabilities, manage_capabilities]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(", ")
  end

  defp space_collection_clause(record_capabilities, actions, collections) do
    if collections != [] and Enum.any?(actions, &(&1 in [:create, :update, :delete])) do
      record_capabilities <> " in " <> Enum.join(collections, ", ")
    else
      record_capabilities
    end
  end

  defp space_action_label(:read_self), do: "read your own records"
  defp space_action_label(:read), do: "read"
  defp space_action_label(:create), do: "create"
  defp space_action_label(:update), do: "update"
  defp space_action_label(:delete), do: "delete"

  defp space_action_label(action) when is_atom(action),
    do: action |> Atom.to_string() |> String.replace("_", " ")

  defp space_action_label(action), do: to_string(action)

  # "Create, update and delete" from [:create, :update, :delete].
  defp verb_list(actions) do
    parts = Enum.map(actions, &Atom.to_string/1)
    last = List.last(parts)
    earlier = parts |> Enum.take(length(parts) - 1) |> Enum.join(", ")

    if(earlier == "", do: last, else: earlier <> " and " <> last)
    |> String.capitalize()
  end
end
