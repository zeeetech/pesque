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

  defp aud_clause("*"), do: " on any service"
  defp aud_clause(nil), do: ""
  defp aud_clause(aud), do: " on " <> aud

  # "Create, update and delete" from [:create, :update, :delete].
  defp verb_list(actions) do
    parts = Enum.map(actions, &Atom.to_string/1)
    last = List.last(parts)
    earlier = parts |> Enum.take(length(parts) - 1) |> Enum.join(", ")

    if(earlier == "", do: last, else: earlier <> " and " <> last)
    |> String.capitalize()
  end
end
