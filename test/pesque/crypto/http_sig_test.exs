defmodule Pesque.Crypto.HttpSigTest do
  use ExUnit.Case, async: true

  alias Pesque.Crypto.HttpSig
  alias Pesque.Crypto.P256

  @now 1_700_000_000

  describe "RFC 8941 serialization" do
    test "serialize_item/2 covers strings, tokens, integers, booleans, bytes, and parameters" do
      assert HttpSig.serialize_item("hello") == ~s("hello")
      assert HttpSig.serialize_item(~s(a"b)) == "\"a\\\"b\""
      assert HttpSig.serialize_item({:token, "abc/def:1"}) == "abc/def:1"
      assert HttpSig.serialize_item(42) == "42"
      assert HttpSig.serialize_item(-7) == "-7"
      assert HttpSig.serialize_item(true) == "?1"
      assert HttpSig.serialize_item(false) == "?0"
      assert HttpSig.serialize_item({:bytes, <<1, 2, 3>>}) == ":AQID:"

      assert HttpSig.serialize_item(1, [{"a", true}, {"b", 2}, {"c", "x"}]) ==
               ~s(1;a;b=2;c="x")
    end

    test "serialize_inner_list/2 preserves item order and item parameters" do
      items = [{{:token, "a"}, [{"x", true}]}, 5, {{:token, "b"}, [{"q", false}]}]

      assert HttpSig.serialize_inner_list(items, [{"p", false}]) ==
               "(a;x 5 b;q=?0);p=?0"
    end

    test "serialize_dictionary/1 handles shorthands, members, and inner lists" do
      dict = [
        {"a", {true, []}},
        {"b", {1, [{"p", true}]}},
        {"c", {:list, [{{:token, "x"}, []}, 2], []}},
        {"d", {:token, "tok"}},
        {"e", true}
      ]

      assert HttpSig.serialize_dictionary(dict) == "a, b=1;p, c=(x 2), d=tok, e"
    end
  end

  describe "RFC 8941 parsing" do
    test "parse_item/1 parses every bare item type with parameters" do
      assert HttpSig.parse_item(~s("hello")) == {:ok, {"hello", []}}

      assert HttpSig.parse_item("hello;foo;bar=1") ==
               {:ok, {{:token, "hello"}, [{"foo", true}, {"bar", 1}]}}

      assert HttpSig.parse_item("-42;x=?0") == {:ok, {-42, [{"x", false}]}}
      assert HttpSig.parse_item("?1") == {:ok, {true, []}}
      assert HttpSig.parse_item(":AQID:") == {:ok, {{:bytes, <<1, 2, 3>>}, []}}

      assert HttpSig.parse_item("") == {:error, :invalid_sf}
      assert HttpSig.parse_item("?2") == {:error, :invalid_sf}
      assert HttpSig.parse_item(":not-base64!:") == {:error, :invalid_sf}
    end

    test "parse_dictionary/1 preserves order and parses inner lists" do
      header = ~s|a=1, b=(x y);p, c, d="hi"|

      assert {:ok, parsed} = HttpSig.parse_dictionary(header)

      assert parsed == [
               {"a", {1, []}},
               {"b", {:list, [{{:token, "x"}, []}, {{:token, "y"}, []}], [{"p", true}]}},
               {"c", {true, []}},
               {"d", {"hi", []}}
             ]

      assert HttpSig.parse_dictionary("") == {:ok, []}
      assert HttpSig.parse_dictionary("a=1,") == {:error, :invalid_sf}
      assert HttpSig.parse_dictionary("A=1") == {:error, :invalid_sf}
    end

    test "canonicalize_sf/1 normalizes dictionaries and falls back to items" do
      assert HttpSig.canonicalize_sf("a=1,b=2") == {:ok, "a=1, b=2"}
      assert HttpSig.canonicalize_sf(~s("hello")) == {:ok, ~s("hello")}
      assert HttpSig.canonicalize_sf("42;p") == {:ok, "42;p"}
      assert HttpSig.canonicalize_sf("a=1,") == {:error, :invalid_sf}
    end
  end

  describe "RFC 9530 Content-Digest" do
    test "content_digest/1 and verify_content_digest/2 agree for a valid body" do
      body = ~s({"ok":true})
      header = HttpSig.content_digest(body)

      assert header == "sha-256=:" <> Base.encode64(:crypto.hash(:sha256, body)) <> ":"
      assert HttpSig.verify_content_digest(header, body) == :ok
    end

    test "verify_content_digest/2 rejects a tampered body and malformed headers" do
      header = HttpSig.content_digest("original")

      assert HttpSig.verify_content_digest(header, "tampered") ==
               {:error, :invalid_content_digest}

      assert HttpSig.verify_content_digest("sha-256=:AAAA:", "body") ==
               {:error, :invalid_content_digest}

      assert HttpSig.verify_content_digest("sha-512=:AAAA:", "body") ==
               {:error, :invalid_content_digest}

      assert HttpSig.verify_content_digest("not a digest", "body") ==
               {:error, :invalid_content_digest}
    end
  end

  describe "RFC 9421 signing with HMAC-SHA256" do
    test "sign/5 and verify/5 round-trip derived components and header fields" do
      body = ~s({"ok":true})
      message = message(body)

      components = [
        "@method",
        "@authority",
        "@path",
        "@query",
        {"content-digest", []},
        "content-type"
      ]

      assert {:ok, signed} =
               HttpSig.sign(
                 "sig1",
                 components,
                 [created: @now, keyid: "kid-1"],
                 message,
                 {:hmac_sha256, "secret"}
               )

      assert String.starts_with?(signed.signature_input, "sig1=(")
      assert String.starts_with?(signed.signature, "sig1=:")
      assert signed.signature_input =~ ~s(alg="hmac-sha256")
      assert signed.signature_base =~ ~s("@method": POST)
      assert signed.signature_base =~ ~s("@authority": example.com)
      assert signed.signature_base =~ ~s("@path": /xrpc/com.atproto.space.getLatestCommit)
      assert signed.signature_base =~ ~s("@query": ?space=at%3Aspace)
      assert signed.signature_base =~ ~s("content-digest": sha-256=:)
      assert signed.signature_base =~ ~s("content-type": application/json)

      resolver = fn %{alg: alg, keyid: keyid} ->
        assert alg == "hmac-sha256"
        assert keyid == "kid-1"
        {:ok, {:hmac_sha256, "secret"}}
      end

      assert {:ok, verified} =
               HttpSig.verify(signed.signature_input, signed.signature, message, resolver,
                 now: @now,
                 expected_alg: "hmac-sha256",
                 exact_components: [
                   "@method",
                   "@authority",
                   "@path",
                   "@query",
                   "content-digest",
                   "content-type"
                 ]
               )

      assert verified.label == "sig1"

      assert Enum.map(verified.components, &elem(&1, 0)) == [
               "@method",
               "@authority",
               "@path",
               "@query",
               "content-digest",
               "content-type"
             ]
    end

    test "sign/5 canonicalizes ;sf header fields and joins repeated values" do
      message = %{
        method: "GET",
        headers: %{
          "x-meta" => "b=2,a=1",
          "x-multi" => ["one", "two"],
          "x-fold" => "first\r\n  second"
        }
      }

      components = [
        {"x-meta", [{"sf", true}]},
        "x-multi",
        "x-fold"
      ]

      assert {:ok, signed} =
               HttpSig.sign("sig1", components, [created: @now], message, {:hmac_sha256, "k"})

      assert signed.signature_base =~ ~s("x-meta";sf: b=2, a=1)
      assert signed.signature_base =~ ~s("x-multi": one, two)
      assert signed.signature_base =~ ~s("x-fold": first second)

      assert {:ok, _verified} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 message,
                 fn _ -> {:ok, {:hmac_sha256, "k"}} end,
                 now: @now
               )
    end

    test "signature verification rejects tampered headers and methods" do
      message = message("sha-256=:AAAA:")

      assert {:ok, signed} =
               HttpSig.sign(
                 "sig1",
                 ["@method", "content-digest"],
                 [created: @now],
                 message,
                 {:hmac_sha256, "secret"}
               )

      resolver = fn _ -> {:ok, {:hmac_sha256, "secret"}} end

      assert {:error, :invalid_signature} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 %{message | method: "GET"},
                 resolver,
                 now: @now
               )

      tampered = put_in(message, [:headers, "content-digest"], "sha-256=:BBBB:")

      assert {:error, :invalid_signature} =
               HttpSig.verify(signed.signature_input, signed.signature, tampered, resolver,
                 now: @now
               )
    end

    test "verification rejects the wrong key, algorithm mismatches, and missing components" do
      message = %{method: "GET"}

      assert {:ok, signed} =
               HttpSig.sign(
                 "sig1",
                 ["@method"],
                 [created: @now],
                 message,
                 {:hmac_sha256, "secret"}
               )

      assert {:error, :invalid_signature} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 message,
                 fn _ -> {:ok, {:hmac_sha256, "other-secret"}} end,
                 now: @now
               )

      assert {:error, :unsupported_algorithm} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 message,
                 fn _ -> {:ok, {:hmac_sha256, "secret"}} end,
                 now: @now,
                 expected_alg: "ecdsa-p256-sha256"
               )

      assert {:error, :invalid_signature} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 message,
                 fn _ -> {:ok, {:es256, <<4, 0::512>>}} end,
                 now: @now
               )

      assert {:error, :missing_required_components} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 message,
                 fn _ -> {:ok, {:hmac_sha256, "secret"}} end,
                 now: @now,
                 required_components: ["@path"]
               )

      assert {:error, :invalid_covered_components} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 message,
                 fn _ -> {:ok, {:hmac_sha256, "secret"}} end,
                 now: @now,
                 exact_components: ["@method", "@path"]
               )
    end

    test "verification rejects tag mismatches and bad timestamps" do
      message = %{method: "GET"}
      resolver = fn _ -> {:ok, {:hmac_sha256, "secret"}} end

      assert {:ok, tagged} =
               HttpSig.sign(
                 "sig1",
                 ["@method"],
                 [created: @now, tag: "atproto-space-commit"],
                 message,
                 {:hmac_sha256, "secret"}
               )

      assert {:error, :invalid_signature_tag} =
               HttpSig.verify(tagged.signature_input, tagged.signature, message, resolver,
                 now: @now,
                 expected_tag: "atproto-space-record"
               )

      assert {:ok, expired} =
               HttpSig.sign(
                 "sig1",
                 ["@method"],
                 [created: @now - 100],
                 message,
                 {:hmac_sha256, "secret"}
               )

      assert {:error, :signature_expired} =
               HttpSig.verify(expired.signature_input, expired.signature, message, resolver,
                 now: @now,
                 max_age: 10
               )

      assert {:ok, future} =
               HttpSig.sign(
                 "sig1",
                 ["@method"],
                 [created: @now + 100],
                 message,
                 {:hmac_sha256, "secret"}
               )

      assert {:error, :signature_from_future} =
               HttpSig.verify(future.signature_input, future.signature, message, resolver,
                 now: @now,
                 clock_skew: 5
               )

      assert {:ok, undated} =
               HttpSig.sign("sig1", ["@method"], [], message, {:hmac_sha256, "secret"})

      assert {:error, :missing_created} =
               HttpSig.verify(undated.signature_input, undated.signature, message, resolver,
                 now: @now,
                 max_age: 10
               )
    end

    test "@target-uri is derived from scheme, authority, path, and query" do
      message = %{
        method: "GET",
        scheme: "https",
        authority: "Example.COM",
        path: "/xrpc/foo",
        query: "a=1"
      }

      assert {:ok, signed} =
               HttpSig.sign(
                 "sig1",
                 ["@target-uri", "@query"],
                 [created: @now],
                 message,
                 {:hmac_sha256, "k"}
               )

      assert signed.signature_base =~ ~s("@target-uri": https://example.com/xrpc/foo?a=1)
      assert signed.signature_base =~ ~s("@query": ?a=1)

      assert {:ok, _verified} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 message,
                 fn _ -> {:ok, {:hmac_sha256, "k"}} end,
                 now: @now
               )
    end
  end

  describe "RFC 9421 signing with ES256" do
    test "sign/5 and verify/5 round-trip and reject a wrong key" do
      {pub, priv} = P256.generate_keypair()
      {other_pub, _other_priv} = P256.generate_keypair()

      message = %{
        target_uri: "https://example.com/xrpc/foo?space=at%3Aspace",
        headers: %{"x-custom" => "hello"}
      }

      assert {:ok, signed} =
               HttpSig.sign(
                 "sig1",
                 ["@target-uri", "x-custom"],
                 [created: @now, tag: "atproto-space-credential"],
                 message,
                 {:es256, priv}
               )

      assert signed.signature_input =~ ~s(alg="ecdsa-p256-sha256")

      assert signed.signature_base =~
               ~s("@target-uri": https://example.com/xrpc/foo?space=at%3Aspace)

      assert signed.signature_base =~ ~s("x-custom": hello)

      assert {:ok, verified} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 message,
                 fn %{alg: alg} ->
                   assert alg == "ecdsa-p256-sha256"
                   {:ok, {:es256, pub}}
                 end,
                 now: @now,
                 expected_alg: ["ecdsa-p256-sha256", "es256"],
                 expected_tag: "atproto-space-credential"
               )

      assert verified.label == "sig1"

      assert {:error, :invalid_signature} =
               HttpSig.verify(
                 signed.signature_input,
                 signed.signature,
                 message,
                 fn _ -> {:ok, {:es256, other_pub}} end,
                 now: @now
               )
    end
  end

  describe "Accept-Signature formatting and parsing" do
    test "format_accept_signature/3 round-trips through parse_accept_signature/1" do
      header =
        HttpSig.format_accept_signature(
          "sig1",
          ["@method", {"content-digest", [{"sf", true}]}],
          keyid: "did:key:zTest",
          alg: "ecdsa-p256-sha256"
        )

      assert header ==
               ~s|sig1=("@method" "content-digest";sf);keyid="did:key:zTest";alg="ecdsa-p256-sha256"|

      assert {:ok, [entry]} = HttpSig.parse_accept_signature(header)
      assert entry.label == "sig1"

      assert entry.components == [
               {"@method", []},
               {"content-digest", [{"sf", true}]}
             ]

      assert entry.params == %{
               "keyid" => "did:key:zTest",
               "alg" => "ecdsa-p256-sha256"
             }
    end

    test "parse_accept_signature/1 rejects malformed headers" do
      assert HttpSig.parse_accept_signature("not a valid header") == {:error, :invalid_sf}
      assert HttpSig.parse_accept_signature("sig1=1") == {:error, :invalid_sf}
      assert HttpSig.parse_accept_signature(%{}) == {:error, :invalid_sf}
    end
  end

  defp message(body) do
    %{
      method: "POST",
      scheme: "https",
      authority: "Example.COM",
      path: "/xrpc/com.atproto.space.getLatestCommit",
      query: "space=at%3Aspace",
      headers: %{
        "content-digest" => HttpSig.content_digest(body),
        "content-type" => "application/json"
      }
    }
  end
end
