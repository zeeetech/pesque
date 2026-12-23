defmodule Pesque.OAuth.SpacePermissionTest do
  use PesqueWeb.ConnCase, async: false

  alias Pesque.OAuth.Permission
  alias Pesque.OAuth.Permission.Format
  alias Pesque.OAuth.PermissionSets
  alias Pesque.OAuth.Token, as: OAuthToken
  alias Pesque.Repo
  alias PesqueWeb.OAuthCase
  alias PesqueWeb.Plugs.Auth

  describe "space scope parsing and serialization" do
    test "parses a bare space scope with RFC 0016 defaults" do
      permission = assert_scope_round_trip("space:space.for-my.circle")

      assert %Permission{
               resource: :space,
               space_type: "space.for-my.circle",
               authority: "self",
               skey: "*",
               collection: [],
               action: nil,
               manage: []
             } = permission
    end

    test "parses and round-trips a wildcard space scope" do
      permission = assert_scope_round_trip("space:*")

      assert %Permission{
               resource: :space,
               space_type: "*",
               authority: "self",
               skey: "*",
               collection: [],
               action: nil,
               manage: []
             } = permission
    end

    test "parses and round-trips the real Kimbia scope" do
      permission =
        assert_scope_round_trip(
          "space:space.for-my.circle?collection=space.for-my.activity&collection=app.kimbia.adventure&manage=create&manage=update"
        )

      assert %Permission{
               resource: :space,
               space_type: "space.for-my.circle",
               collection: ["space.for-my.activity", "app.kimbia.adventure"],
               manage: [:create, :update]
             } = permission
    end

    test "parses and round-trips explicit authority, skey, action, and manage values" do
      assert %Permission{authority: "did:plc:abc123def456"} =
               assert_scope_round_trip("space:space.for-my.circle?authority=did:plc:abc123def456")

      assert %Permission{authority: "self"} =
               assert_scope_round_trip("space:space.for-my.circle?authority=self")

      assert %Permission{authority: "*"} =
               assert_scope_round_trip("space:space.for-my.circle?authority=*")

      assert %Permission{skey: "my-key"} =
               assert_scope_round_trip("space:space.for-my.circle?skey=my-key")

      assert %Permission{skey: "*"} =
               assert_scope_round_trip("space:space.for-my.circle?skey=*")

      assert %Permission{action: [:read_self]} =
               assert_scope_round_trip("space:space.for-my.circle?action=read_self")

      assert %Permission{action: [:read, :create]} =
               assert_scope_round_trip("space:space.for-my.circle?action=read&action=create")

      assert %Permission{manage: [:create, :update, :delete]} =
               assert_scope_round_trip(
                 "space:space.for-my.circle?manage=create&manage=update&manage=delete"
               )
    end

    test "rejects invalid space scopes" do
      for scope <- ["space:com.example.*", "space:not-an-nsid"] do
        assert {:error, {:bad_positional, :space}} = Permission.parse_scope(scope)
      end

      assert {:error, {:bad_parameter, "authority"}} =
               Permission.parse_scope("space:space.for-my.circle?authority=notadid")

      assert {:error, {:bad_parameter, "authority"}} =
               Permission.parse_scope(
                 "space:space.for-my.circle?authority=did:plc:abc123def456&authority=self"
               )

      assert {:error, {:bad_parameter, "skey"}} =
               Permission.parse_scope("space:space.for-my.circle?skey=")

      assert {:error, {:bad_parameter, "skey"}} =
               Permission.parse_scope("space:space.for-my.circle?skey=my-key&skey=another")

      assert {:error, {:bad_parameter, "collection"}} =
               Permission.parse_scope("space:space.for-my.circle?collection=not-an-nsid")

      assert {:error, {:bad_parameter, "action"}} =
               Permission.parse_scope("space:space.for-my.circle?action=fly")

      assert {:error, {:bad_parameter, "manage"}} =
               Permission.parse_scope("space:space.for-my.circle?manage=fly")

      assert {:error, {:bad_parameter, "foo"}} =
               Permission.parse_scope("space:space.for-my.circle?foo=bar")
    end
  end

  describe "space permission set members" do
    test "round-trips a default space permission set member" do
      member = %{
        "type" => "permission",
        "resource" => "space",
        "spaceType" => "space.for-my.circle"
      }

      assert {:ok, permission} = Permission.from_set_member(member)

      assert %Permission{
               resource: :space,
               space_type: "space.for-my.circle",
               authority: "self",
               skey: "*",
               collection: [],
               action: nil,
               manage: []
             } = permission

      assert Permission.to_set_member(permission) == member
    end

    test "round-trips an explicit space permission set member" do
      member = %{
        "type" => "permission",
        "resource" => "space",
        "spaceType" => "space.for-my.circle",
        "authority" => "did:plc:abc123def456",
        "skey" => "my-key",
        "collection" => ["space.for-my.activity"],
        "action" => ["read", "create"],
        "manage" => ["create", "update"]
      }

      assert {:ok, permission} = Permission.from_set_member(member)

      assert %Permission{
               resource: :space,
               space_type: "space.for-my.circle",
               authority: "did:plc:abc123def456",
               skey: "my-key",
               collection: ["space.for-my.activity"],
               action: [:read, :create],
               manage: [:create, :update]
             } = permission

      assert {:ok, ^permission} =
               Permission.from_set_member(Permission.to_set_member(permission))
    end

    test "rejects a wildcard spaceType in a permission set member" do
      assert :skip =
               Permission.from_set_member(%{
                 "type" => "permission",
                 "resource" => "space",
                 "spaceType" => "*"
               })
    end

    test "permission set expansion only accepts space types in the set namespace" do
      assert PermissionSets.namespace_allows?("space.for-my.authOnly", "space.for-my.circle")

      refute PermissionSets.namespace_allows?(
               "space.for-my.authOnly",
               "app.kimbia.adventure"
             )

      include = %Permission{resource: :include, nsid: "space.for-my.authOnly"}

      allowed_doc =
        permission_set_doc(%{
          "type" => "permission",
          "resource" => "space",
          "spaceType" => "space.for-my.circle"
        })

      assert [%Permission{resource: :space, space_type: "space.for-my.circle"}] =
               PermissionSets.expand(include, allowed_doc)

      denied_doc =
        permission_set_doc(%{
          "type" => "permission",
          "resource" => "space",
          "spaceType" => "app.kimbia.adventure"
        })

      assert [] = PermissionSets.expand(include, denied_doc)
    end
  end

  describe "resolve_self/2" do
    test "rewrites self and nil authority to the granting DID" do
      did = "did:plc:grantee123"

      for authority <- ["self", nil] do
        permission = %Permission{resource: :space, authority: authority}

        assert %Permission{authority: ^did} = Permission.resolve_self(permission, did)
      end
    end

    test "leaves explicit DIDs and wildcard authority unchanged" do
      did = "did:plc:grantee123"
      explicit = "did:plc:explicit123"

      assert %Permission{authority: ^explicit} =
               Permission.resolve_self(
                 %Permission{resource: :space, authority: explicit},
                 did
               )

      assert %Permission{authority: "*"} =
               Permission.resolve_self(%Permission{resource: :space, authority: "*"}, did)
    end
  end

  describe "OAuth issuance" do
    test "stores the resolved DID as the authority in persisted token grants" do
      key = OAuthCase.dpop_key()
      scope = "atproto space:space.for-my.circle"
      client = OAuthCase.client_id(scope: scope)
      user = insert_account("space-issuance")

      granted = OAuthCase.tokens_for(user, key, client_id: client, scope: scope)

      assert granted.token_conn.status == 200
      assert %{"access_token" => _access_token} = OAuthCase.json(granted.token_conn)

      row = Repo.get_by(OAuthToken, kind: "access", did: user.did)

      assert row
      assert row.grants == "space:space.for-my.circle?authority=#{user.did}"
    end
  end

  describe "covers?/2" do
    test "read covers read and read_self, but read_self does not cover read" do
      read_grant = space_grant(action: [:read])

      assert Permission.covers?(read_grant, space_req(action: [:read_self]))
      assert Permission.covers?(read_grant, space_req(action: [:read]))

      refute Permission.covers?(
               space_grant(action: [:read_self]),
               space_req(action: [:read])
             )
    end

    test "default actions cover all standard space actions" do
      grant = space_grant(action: nil)

      for action <- [:read, :create, :update, :delete] do
        assert Permission.covers?(grant, space_req(action: [action]))
      end
    end

    test "create, update, and delete enforce collection matching" do
      for action <- [:create, :update, :delete] do
        required = space_req(action: [action], collection: ["space.for-my.activity"])

        assert Permission.covers?(
                 space_grant(action: [action], collection: ["*"]),
                 required
               )

        refute Permission.covers?(
                 space_grant(action: [action], collection: []),
                 required
               )

        assert Permission.covers?(
                 space_grant(action: [action], collection: ["space.for-my.activity"]),
                 required
               )

        refute Permission.covers?(
                 space_grant(action: [action], collection: ["app.kimbia.adventure"]),
                 required
               )
      end
    end

    test "manage ignores collection" do
      grant =
        space_grant(
          collection: ["app.kimbia.adventure"],
          manage: [:create]
        )

      required =
        space_req(
          collection: ["space.for-my.activity"],
          action: [],
          manage: [:create]
        )

      assert Permission.covers?(grant, required)
    end

    test "read and read_self ignore collection" do
      for action <- [:read, :read_self] do
        grant =
          space_grant(
            action: [action],
            collection: ["app.kimbia.adventure"]
          )

        required =
          space_req(
            action: [action],
            collection: ["space.for-my.activity"]
          )

        assert Permission.covers?(grant, required)
      end
    end

    test "matches authority" do
      required = space_req(authority: "did:plc:user1", action: [:read])

      assert Permission.covers?(
               space_grant(authority: "*", action: [:read]),
               required
             )

      assert Permission.covers?(
               space_grant(authority: "did:plc:user1", action: [:read]),
               required
             )

      refute Permission.covers?(
               space_grant(authority: "did:plc:user2", action: [:read]),
               required
             )

      refute Permission.covers?(
               space_grant(authority: "self", action: [:read]),
               required
             )

      assert Permission.covers?(
               space_grant(authority: "self", action: [:read]),
               space_req(authority: "self", action: [:read])
             )
    end

    test "matches space_type" do
      required = space_req(space_type: "app.kimbia.adventure", action: [:read])

      assert Permission.covers?(
               space_grant(space_type: "*", action: [:read]),
               required
             )

      assert Permission.covers?(
               space_grant(space_type: "app.kimbia.adventure", action: [:read]),
               required
             )

      refute Permission.covers?(
               space_grant(space_type: "space.for-my.circle", action: [:read]),
               required
             )
    end

    test "matches skey" do
      required = space_req(skey: "my-key", action: [:read])

      assert Permission.covers?(space_grant(skey: "*", action: [:read]), required)
      assert Permission.covers?(space_grant(skey: nil, action: [:read]), required)
      assert Permission.covers?(space_grant(skey: "my-key", action: [:read]), required)
      refute Permission.covers?(space_grant(skey: "other-key", action: [:read]), required)
    end

    test "transition:generic does not cover space permissions" do
      transition_grant = %Permission{resource: :transition_generic}

      for required <- [
            space_req(action: [:read]),
            space_req(action: [:delete]),
            space_req(action: [], manage: [:create])
          ] do
        refute Permission.covers?(transition_grant, required)
      end
    end

    test "space_required/1 builds an exact required space permission" do
      assert %Permission{
               resource: :space,
               space_type: "space.for-my.circle",
               authority: "did:plc:abc123def456",
               skey: "my-key",
               collection: ["space.for-my.activity"],
               action: [:read, :create],
               manage: [:update]
             } =
               Permission.space_required(
                 space_type: "space.for-my.circle",
                 authority: "did:plc:abc123def456",
                 skey: "my-key",
                 collection: ["space.for-my.activity"],
                 action: [:read, :create],
                 manage: [:update]
               )
    end
  end

  describe "Format.describe/1" do
    test "formats a normal space permission" do
      assert Format.describe(%Permission{
               resource: :space,
               space_type: "space.for-my.circle"
             }) ==
               "Access space.for-my.circle spaces (read, create, update, delete)"
    end

    test "formats a wildcard space permission with a broad-access warning" do
      assert {:ok, permission} = Permission.parse_scope("space:*?authority=*")

      assert Format.describe(permission) ==
               "Warning: broad access to all spaces of any type on any account (read, create, update, delete)"
    end

    test "formats target, actions, manage operations, and collections" do
      permission = %Permission{
        resource: :space,
        space_type: "space.for-my.circle",
        authority: "did:plc:abc123def456",
        skey: "my-key",
        collection: ["space.for-my.activity"],
        action: [:read_self, :create],
        manage: [:update]
      }

      assert Format.describe(permission) ==
               "Access space.for-my.circle spaces owned by did:plc:abc123def456 (key my-key) (read your own records, create in space.for-my.activity, manage (update))"
    end
  end

  describe "OAuth consent screen" do
    test "renders a single space scope cleanly" do
      key = OAuthCase.dpop_key()
      scope = "atproto space:space.for-my.circle"
      client = OAuthCase.client_id(scope: scope)

      pushed = OAuthCase.par(key, client_id: client, scope: scope)
      page = OAuthCase.authorize_page(pushed.request_uri, client, "en")

      assert page.status == 200
      assert page.resp_body =~ ~s(name="scopes[]")
      assert page.resp_body =~ "Access space.for-my.circle spaces (read, create, update, delete)"
    end

    test "collapses four space scopes into the spaces group summary" do
      scopes = [
        "space:space.for-my.circle?action=read",
        "space:space.for-my.activity?action=read",
        "space:space.for-my.record?action=read",
        "space:space.for-my.note?action=read"
      ]

      scope = "atproto " <> Enum.join(scopes, " ")
      key = OAuthCase.dpop_key()
      client = OAuthCase.client_id(scope: scope)

      pushed = OAuthCase.par(key, client_id: client, scope: scope)
      page = OAuthCase.authorize_page(pushed.request_uri, client, "en")

      assert page.status == 200
      assert page.resp_body =~ "Spaces (4 permissions)"
      assert page.resp_body =~ "<details><summary>Spaces (4 permissions)</summary>"
    end
  end

  describe "Plugs.Auth require: :space_oauth" do
    test "rejects a legacy session bearer token" do
      user = insert_account("space-legacy")
      legacy_token = token(user)

      conn =
        build_conn(:get, "/xrpc/com.atproto.space.listSpaces")
        |> put_req_header("authorization", "Bearer " <> legacy_token)

      result = Auth.call(conn, Auth.init(require: :space_oauth))

      assert result.status == 401
      assert result.halted
      assert get_resp_header(result, "www-authenticate") == [~s(DPoP error="invalid_token")]
      assert OAuthCase.error(result) == "AuthenticationRequired"
    end

    test "accepts a valid OAuth DPoP token and assigns the authenticated context" do
      key = OAuthCase.dpop_key()
      scope = "atproto space:space.for-my.circle"
      client = OAuthCase.client_id(scope: scope)
      user = insert_account("space-oauth")

      granted = OAuthCase.tokens_for(user, key, client_id: client, scope: scope)

      assert granted.token_conn.status == 200
      assert %{"access_token" => access_token} = OAuthCase.json(granted.token_conn)

      path = "/xrpc/com.atproto.space.listSpaces"
      nonce = OAuthCase.nonce_from(granted.token_conn) || granted.nonce
      proof = OAuthCase.proof(key, "GET", path, ath: access_token, nonce: nonce)

      conn =
        build_conn(:get, path)
        |> put_req_header("authorization", "DPoP " <> access_token)
        |> put_req_header("dpop", proof)

      result = Auth.call(conn, Auth.init(require: :space_oauth))

      assert result.status in [nil, 200]
      refute result.halted
      assert result.assigns.current_user.did == user.did
      assert result.assigns.grants
      assert result.assigns.auth_kind == :oauth
      assert result.assigns.client_id == client

      assert Enum.any?(result.assigns.grants, fn grant ->
               grant.resource == :space and grant.authority == user.did
             end)
    end
  end

  defp assert_scope_round_trip(scope) do
    assert {:ok, permission} = Permission.parse_scope(scope)
    serialized = Permission.serialize(permission)
    assert is_binary(serialized)
    assert {:ok, ^permission} = Permission.parse_scope(serialized)
    permission
  end

  defp permission_set_doc(member) do
    %{
      "defs" => %{
        "main" => %{
          "type" => "permission-set",
          "permissions" => [member]
        }
      }
    }
  end

  defp space_grant(overrides) do
    struct(
      %Permission{
        resource: :space,
        space_type: "space.for-my.circle",
        authority: "self",
        skey: "*",
        collection: [],
        action: nil,
        manage: []
      },
      overrides
    )
  end

  defp space_req(overrides) do
    Permission.space_required(
      Keyword.merge(
        [
          space_type: "space.for-my.circle",
          authority: "self",
          skey: "*",
          collection: [],
          action: [],
          manage: []
        ],
        overrides
      )
    )
  end
end
