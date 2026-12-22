defmodule Pesque.OAuth.GrantsTest do
  @moduledoc """
  The grant set a scope string carries, and the three queries the plug and
  the session controller ask of it.

  The atproto rule is the one to watch: every client must carry it as the
  OAuth profile marker, and it confers no resource grants on its own, so a
  bare atproto token or a consent-page uncheck never widens back to full
  access. Full account access is the internal full_access grant carried only
  by the account-password session scope.
  """

  use ExUnit.Case, async: true

  alias Pesque.OAuth.Grants
  alias Pesque.OAuth.Permission

  test "a bare atproto string carries no grants" do
    assert Grants.parse("atproto") == []
  end

  test "a bare atproto permits nothing and reveals no email or preferences" do
    grants = Grants.parse("atproto")

    for required <- [
          Permission.repo_required("app.bsky.feed.post", [:create]),
          Permission.repo_required("*", [:delete]),
          Permission.blob_required("image/jpeg"),
          Permission.rpc_required(
            "app.bsky.feed.getFeedSkeleton",
            "did:web:api.bsky.app#appview"
          ),
          Permission.rpc_required(:any, "did:web:relay.example.com#svc"),
          Permission.account_required(:email, :read),
          Permission.account_required(:email, :manage),
          Permission.account_required(:repo, :read),
          Permission.account_required(:repo, :manage),
          Permission.identity_required(:handle),
          Permission.identity_required(:*)
        ] do
      refute Grants.permits?(grants, required), inspect(required)
    end

    refute Grants.email_visible?(grants)
    refute Grants.preferences?(grants, :get)
    refute Grants.preferences?(grants, :put)
  end

  test "atproto beside another scope is the marker, and the other scope is the grant" do
    assert [%Permission{resource: :transition_generic}] =
             Grants.parse("atproto transition:generic")

    assert [%Permission{resource: :transition_email}] = Grants.parse("atproto transition:email")

    assert [%Permission{resource: :repo, collection: ["app.bsky.feed.post"]}] =
             Grants.parse("atproto repo:app.bsky.feed.post")
  end

  test "a string with several scopes carries one grant per scope, order preserved" do
    grants = Grants.parse("atproto transition:generic transition:chat.bsky")

    assert [%Permission{resource: :transition_generic}, %Permission{resource: :transition_chat}] =
             grants
  end

  test "an unparseable scope contributes nothing, never a failure" do
    assert Grants.parse("atproto transition:generic nope:nope") ==
             [%Permission{resource: :transition_generic}]

    assert Grants.parse("") == []
    assert Grants.parse(nil) == []
    assert Grants.parse("   ") == []
  end

  # An include rides as its own grant: it covers nothing until expansion
  # replaces it, so an unresolved set is inert rather than fatal here. It is
  # the shell above this module that turns it into concrete permissions.
  test "an include rides as the inert grant the set stands for" do
    assert [%Permission{resource: :include, nsid: "app.example.authFull", aud: nil}] =
             Grants.parse("atproto include:app.example.authFull")
  end

  test "duplicates collapse and atproto drops" do
    assert Grants.parse("atproto atproto") == []

    assert Grants.parse("atproto transition:generic transition:generic") == [
             %Permission{resource: :transition_generic}
           ]
  end

  describe "from_session_scope" do
    # The app-password tier is the transition:generic grant set in effect, not
    # a parallel one: the same struct parse/1 produces for the scope string the
    # oauth spec defines as the app-password authorization level, so the same
    # coverage rules answer for both.
    test "com.atproto.appPass is the transition:generic grant set" do
      assert Grants.from_session_scope("com.atproto.appPass") ==
               Grants.parse("atproto transition:generic")
    end

    test "the account password is full_access and the privileged tier is the transition tiers" do
      assert Grants.from_session_scope("com.atproto.access") == [
               %Permission{resource: :full_access}
             ]

      assert Grants.from_session_scope("com.atproto.appPassPrivileged") == [
               %Permission{resource: :transition_generic},
               %Permission{resource: :transition_chat},
               %Permission{resource: :transition_email}
             ]
    end

    test "the privileged app-password tier is the transition tiers and nothing above them" do
      grants = Grants.from_session_scope("com.atproto.appPassPrivileged")

      assert Grants.permits?(
               grants,
               Permission.repo_required("app.bsky.feed.post", [:create, :update, :delete])
             )

      assert Grants.permits?(grants, Permission.blob_required("image/jpeg"))

      assert Grants.permits?(
               grants,
               Permission.rpc_required(
                 "app.bsky.feed.getFeedSkeleton",
                 "did:web:api.bsky.app#appview"
               )
             )

      assert Grants.permits?(
               grants,
               Permission.rpc_required(
                 "chat.bsky.convo.getMessages",
                 "did:web:chat.example.com#svc"
               )
             )

      assert Grants.email_visible?(grants)
      assert Grants.preferences?(grants, :get)
      assert Grants.preferences?(grants, :put)

      refute Grants.permits?(grants, Permission.identity_required(:handle))
      refute Grants.permits?(grants, Permission.identity_required(:*))
      refute Grants.permits?(grants, Permission.account_required(:email, :manage))
      refute Grants.permits?(grants, Permission.account_required(:repo, :read))
      refute Grants.permits?(grants, Permission.account_required(:repo, :manage))

      refute Grants.permits?(
               grants,
               Permission.rpc_required(:any, "did:web:relay.example.com#svc")
             )
    end

    test "the account password keeps full access through the internal full_access grant" do
      grants = Grants.from_session_scope("com.atproto.access")

      assert Grants.permits?(grants, Permission.repo_required("*", [:create]))
      assert Grants.permits?(grants, Permission.blob_required("image/jpeg"))

      assert Grants.permits?(
               grants,
               Permission.rpc_required(:any, "did:web:relay.example.com#svc")
             )

      assert Grants.permits?(grants, Permission.account_required(:repo, :manage))
      assert Grants.permits?(grants, Permission.identity_required(:*))
      assert Grants.email_visible?(grants)
    end

    test "a scope this server never issued contributes nothing" do
      assert Grants.from_session_scope("com.atproto.refresh") == []
      assert Grants.from_session_scope("something.else") == []
      assert Grants.from_session_scope(nil) == []
    end
  end

  test "the email is visible to full access, the email transition, and account:email" do
    refute Grants.email_visible?(Grants.parse("atproto"))
    assert Grants.email_visible?(Grants.from_session_scope("com.atproto.access"))
    assert Grants.email_visible?(Grants.parse("atproto transition:email"))
    assert Grants.email_visible?(Grants.parse("atproto account:email"))
    assert Grants.email_visible?(Grants.parse("atproto account:email?action=manage"))

    # The compat narrowing: a generic token is an app password, and an app
    # password never saw the email.
    refute Grants.email_visible?(Grants.parse("atproto transition:generic"))
    refute Grants.email_visible?(Grants.parse("atproto repo:app.bsky.feed.post"))
    refute Grants.email_visible?(Grants.parse(""))
  end

  test "account:status manage is permitted by full access and account:status?action=manage only" do
    required = Permission.account_required(:status, :manage)

    assert Grants.permits?(Grants.from_session_scope("com.atproto.access"), required)
    assert Grants.permits?(Grants.parse("atproto account:status?action=manage"), required)

    refute Grants.permits?(Grants.parse("atproto"), required)
    refute Grants.permits?(Grants.parse("atproto account:status"), required)
    refute Grants.permits?(Grants.parse("atproto transition:generic"), required)
    refute Grants.permits?(Grants.parse("atproto account:repo?action=manage"), required)

    read_required = Permission.account_required(:status, :read)
    assert Grants.permits?(Grants.parse("atproto account:status"), read_required)
    assert Grants.permits?(Grants.parse("atproto account:status?action=manage"), read_required)
  end

  test "preferences answer to full access, the generic transition, and a named rpc" do
    for grants <- [
          Grants.from_session_scope("com.atproto.access"),
          Grants.parse("atproto transition:generic"),
          Grants.parse(
            "atproto rpc:app.bsky.actor.getPreferences?aud=did:web:api.bsky.app%23appview"
          )
        ] do
      assert Grants.preferences?(grants, :get), inspect(grants)
    end

    for grants <- [
          Grants.from_session_scope("com.atproto.access"),
          Grants.parse("atproto transition:generic"),
          Grants.parse(
            "atproto rpc:app.bsky.actor.putPreferences?aud=did:web:api.bsky.app%23appview"
          )
        ] do
      assert Grants.preferences?(grants, :put), inspect(grants)
    end

    refute Grants.preferences?(Grants.parse("atproto"), :get)
    refute Grants.preferences?(Grants.parse("atproto"), :put)

    # A named rpc grant covers its one method, not the other one.
    refute Grants.preferences?(
             Grants.parse(
               "atproto rpc:app.bsky.actor.getPreferences?aud=did:web:api.bsky.app%23appview"
             ),
             :put
           )

    refute Grants.preferences?(Grants.parse("atproto repo:app.bsky.feed.post"), :get)
  end
end
