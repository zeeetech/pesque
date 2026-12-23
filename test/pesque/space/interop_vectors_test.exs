defmodule Pesque.Space.InteropVectorsTest do
  use ExUnit.Case, async: true

  alias Pesque.{Base58, CBOR, CID, Varint}
  alias Pesque.Crypto.{Blake3, HPKE, HttpSig, LtHash, P256, Star}
  alias Pesque.Space.{Mac, Store}

  @now 1_700_000_000

  # BLAKE3 official vectors for the `i mod 251` input pattern.
  @blake3_vectors [
    {0, "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"},
    {1, "2d3adedff11b61f14c886e35afa036736dcd87a74d27b5c1510225d0f592e213"},
    {64, "4eed7141ea4a5cd4b788606bd23f46e212af9cacebacdc7d1f4c6dc7f2511b98"},
    {1024, "42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af7"},
    {1025, "d00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444"},
    {2048, "e776b6028c7cd22a4d0ba182a8bf62205d2ef576467e838ed6f2529b85fba24a"}
  ]

  @blake3_xof_2048_sha256 "281cab8340554ba0cc16a54b228d41b22bab20476fc82f1eda62a0fb113933da"
  @blake3_xof_2048_tail32 "5b4c0c6a947f8a989e3c36af6f4888253f4cbaf83bc767921654b67848c65155"

  @lthash_empty_digest "e5a00aa9991ac8a5ee3109844d84a55583bd20572ad3ffcd42792f3c36b183ad"
  @lthash_records [
    {"app.bsky.feed.post", "3kabc", "bafyrecord1"},
    {"app.bsky.feed.like", "3kdef", "bafyrecord2"},
    {"app.bsky.feed.repost", "3kghi", "bafyrecord3"}
  ]
  @lthash_records_digest "2c265320d65cf092bd6253784f28bd8cab7ebd6e7ef85107bc8979072d6dda08"

  @commit_cbor_hex "a56372657668336b636f6d6d69746376657201646461746158202c265320d65cf092bd6253784f28bd8cab7ebd6e7ef85107bc8979072d6dda08647265706f716469643a706c633a777269746572313233657370616365783a61743a73706163652f6469643a706c633a616c6963653132332f636f6d2e617470726f746f2e706572736f6e616c73706163652f737061636531"
  @commit_cid "bafyreif3sqaetw7kpkvb4p7tbcsypbe5ags3knoeom66o7go4lc2fzrtdm"

  @kimbia_multibase "zDnaesmudVCWNxKNCmVPjbM7oePD6eojwsHmKDPHkTRke2Wjv"
  @kimbia_compressed "0396474ce5904b6cda07b5e8c31194de1d5f42bd507ad3151710cf44c73748b025"
  @kimbia_uncompressed "0496474ce5904b6cda07b5e8c31194de1d5f42bd507ad3151710cf44c73748b025d764d36a3fae71fec5f82bcdf4ecf052d712aa991d60ef48902d1f7d06ee1b3d"

  @group_order 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
  @es256_private Base.decode16!(
                   "4995788ef4b9d6132b249ce59a77281493eb39af373d236a1fe415cb0c2d7beb",
                   case: :lower
                 )
  @es256_compressed "02a92719c6195d5085104f469a8b9814d5838ff72b60501e2c4466e5e67b325ac9"
  @es256_multibase "zDnaebpGXaFZF3cYQKsq7KiB7ToEhU959gHqp4q2P91FQzJ6k"

  @ikm_e Base.decode16!(
           "4270e54ffd08d79d5928020af4686d8f6b7d35dbe470265f1f5aa22816ce860e",
           case: :lower
         )
  @pk_e "04a92719c6195d5085104f469a8b9814d5838ff72b60501e2c4466e5e67b325ac98536d7b61a1af4b78e5b7f951c0900be863c403ce65c9bfcb9382657222d18c4"
  @sk_e "4995788ef4b9d6132b249ce59a77281493eb39af373d236a1fe415cb0c2d7beb"
  @ikm_r Base.decode16!(
           "668b37171f1072f3cf12ea8a236a45df23fc13b82af3609ad1e354f6ef817550",
           case: :lower
         )
  @pk_r "04fe8c19ce0905191ebc298a9245792531f26f0cece2460639e8bc39cb7f706a826a779b4cf969b8a0e539c7f62fb3d30ad6aa8f80e30f1d128aafd68a2ce72ea0"
  @sk_r "f3ce7fdae57e1a310d87f1ebbde6f328be0a99cdbcadf4d6589cf29de4b8ffd2"
  @atproto_mac_export "f8fe2a1336520ffa467c4085cbe3947a30eeaedc2b609239207684379ceca7a5"

  @hmac_key "0123456789abcdef0123456789abcdef"
  @hmac_components ["@method", "@authority", "@path", "@query", "content-type"]
  @canonical_signature_base ~s|"@method": GET
"@authority": example.com
"@path": /xrpc/com.atproto.space.getLatestCommit
"@query": ?space=at%3Aspace
"content-type": application/json
"@signature-params": ("@method" "@authority" "@path" "@query" "content-type");created=1700000000;keyid="kid-1"|
  @hmac_signature_input ~s|sig1=("@method" "@authority" "@path" "@query" "content-type");created=1700000000;keyid="kid-1";alg="hmac-sha256"|
  @hmac_signature "sig1=:4W4e5N7Z3lIA8VpPQT8QD+XVsQTdbB2z1zFyGe3oGLc=:"

  @enc_did_key "did:key:zDnaesmudVCWNxKNCmVPjbM7oePD6eojwsHmKDPHkTRke2Wjv"
  @commit_header ~s|space="at:space/did:plc:alice123/com.atproto.personalspace/space1", repo="did:plc:writer123", rev="3kcommit", cid="bafyreif3sqaetw7kpkvb4p7tbcsypbe5ags3knoeom66o7go4lc2fzrtdm", space-rev="3kspace"|
  @commit_signature_input ~s|sig1=("atproto-space-commit";sf);created=1700000000;keyid="did:key:zDnaesmudVCWNxKNCmVPjbM7oePD6eojwsHmKDPHkTRke2Wjv";alg="hmac-sha256";tag="atproto-space-commit"|
  @commit_signature "sig1=:drjHkxGydm7XyI/2FR9W4sOB8V0XA+eK1osq5FEsa88=:"
  @record_header ~s|uri="at:space/did:plc:alice123/com.atproto.personalspace/space1/did:plc:writer123/app.bsky.feed.post/3kabc", cid="bafyrecord123", rev="3krecord"|
  @record_signature_input ~s|sig1=("atproto-space-record";sf);created=1700000000;keyid="did:key:zDnaesmudVCWNxKNCmVPjbM7oePD6eojwsHmKDPHkTRke2Wjv";alg="hmac-sha256";tag="atproto-space-record"|
  @record_signature "sig1=:YBt4p/vlecSxwJB+SvIfXj8z878E1vvKTcFEZwuBAes=:"

  @repo_header_cbor_hex "a66372657668336b636f6d6d6974647265706f716469643a706c633a777269746572313233657370616365783a61743a73706163652f6469643a706c633a616c6963653132332f636f6d2e617470726f746f2e706572736f6e616c73706163652f7370616365316770726f66696c6572617470726f746f2d73706163652d7265706f6776657273696f6e0169636f6d6d69744369646a62616679636f6d6d6974"
  @repo_entry_cbor_hex "48a4636369646d626166797265636f726431323364726b657965336b6162636474797065667265636f72646a636f6c6c656374696f6e726170702e62736b792e666565642e706f7374"
  @repo_archive_hex "2a6c0100a001a66372657668336b636f6d6d6974647265706f716469643a706c633a777269746572313233657370616365783a61743a73706163652f6469643a706c633a616c6963653132332f636f6d2e617470726f746f2e706572736f6e616c73706163652f7370616365316770726f66696c6572617470726f746f2d73706163652d7265706f6776657273696f6e0169636f6d6d69744369646a62616679636f6d6d697448a4636369646d626166797265636f726431323364726b657965336b6162636474797065667265636f72646a636f6c6c656374696f6e726170702e62736b792e666565642e706f7374"
  @meta_header_cbor_hex "a4657370616365783a61743a73706163652f6469643a706c633a616c6963653132332f636f6d2e617470726f746f2e706572736f6e616c73706163652f7370616365316770726f66696c6572617470726f746f2d73706163652d6d6574616776657273696f6e0168737061636552657667336b7370616365"
  @meta_entry_cbor_hex "30a463646964716469643a706c633a7772697465723132336472656164f56474797065666d656d626572657772697465f5"
  @meta_archive_hex "2a6c010078a4657370616365783a61743a73706163652f6469643a706c633a616c6963653132332f636f6d2e617470726f746f2e706572736f6e616c73706163652f7370616365316770726f66696c6572617470726f746f2d73706163652d6d6574616776657273696f6e0168737061636552657667336b737061636530a463646964716469643a706c633a7772697465723132336472656164f56474797065666d656d626572657772697465f5"

  describe "BLAKE3 official vectors" do
    test "hash/1 matches the published i mod 251 vectors" do
      Enum.each(@blake3_vectors, fn {length, expected} ->
        digest = length |> blake3_input() |> Blake3.hash()

        assert byte_size(digest) == 32
        assert Base.encode16(digest, case: :lower) == expected
      end)
    end

    test "xof/2 keeps a stable 2048-byte prefix and tail" do
      data = blake3_input(2048)
      xof = Blake3.xof(data, 2048)

      assert byte_size(xof) == 2048
      assert binary_part(xof, 0, 32) == Blake3.hash(data)
      assert Base.encode16(:crypto.hash(:sha256, xof), case: :lower) == @blake3_xof_2048_sha256
      assert Base.encode16(binary_part(xof, 2016, 32), case: :lower) == @blake3_xof_2048_tail32
      assert xof == Blake3.xof(data, 2048)
    end
  end

  describe "LtHash16" do
    test "empty state and digest are exact" do
      empty = LtHash.empty()

      assert byte_size(empty) == 2048
      assert empty == :binary.copy(<<0>>, 2048)
      assert Base.encode16(LtHash.digest(empty), case: :lower) == @lthash_empty_digest
      assert LtHash.digest(empty) == :crypto.hash(:sha256, :binary.copy(<<0>>, 2048))
    end

    test "format_element and record helpers are deterministic" do
      [first | _] = @lthash_records
      {collection, rkey, cid} = first
      element = "#{collection}/#{rkey}/#{cid}"

      assert LtHash.format_element(collection, rkey, cid) == element

      assert LtHash.add_record(LtHash.empty(), collection, rkey, cid) ==
               LtHash.add(LtHash.empty(), element)
    end

    test "record additions commute across every permutation" do
      [a, b, c] = @lthash_records

      permutations = [
        [a, b, c],
        [a, c, b],
        [b, a, c],
        [b, c, a],
        [c, a, b],
        [c, b, a]
      ]

      Enum.each(permutations, fn records ->
        state =
          Enum.reduce(records, LtHash.empty(), fn record, acc -> add_record(acc, record) end)

        assert Base.encode16(LtHash.digest(state), case: :lower) == @lthash_records_digest
      end)
    end

    test "adding and removing the same records returns the empty digest" do
      state =
        Enum.reduce(@lthash_records, LtHash.empty(), fn record, acc -> add_record(acc, record) end)

      state =
        @lthash_records
        |> Enum.reverse()
        |> Enum.reduce(state, fn record, acc -> remove_record(acc, record) end)

      assert state == LtHash.empty()
      assert Base.encode16(LtHash.digest(state), case: :lower) == @lthash_empty_digest
    end

    test "Store.build_commit/4 is deterministic DAG-CBOR plus CID" do
      state =
        Enum.reduce(@lthash_records, LtHash.empty(), fn record, acc -> add_record(acc, record) end)

      commit =
        Store.build_commit(
          "did:plc:writer123",
          "at:space/did:plc:alice123/com.atproto.personalspace/space1",
          "3kcommit",
          state
        )

      assert commit.data == Base.decode16!(@lthash_records_digest, case: :lower)
      assert Base.encode16(commit.commit_cbor, case: :lower) == @commit_cbor_hex
      assert commit.commit_cid == @commit_cid

      assert commit ==
               Store.build_commit(
                 "did:plc:writer123",
                 "at:space/did:plc:alice123/com.atproto.personalspace/space1",
                 "3kcommit",
                 state
               )

      assert CBOR.encode(commit.commit) == commit.commit_cbor
      assert commit.commit_cbor |> CID.from_data() |> CID.to_string() == @commit_cid
    end
  end

  describe "P-256 multikey and ES256" do
    test "Kimbia atproto_kem did:key decodes and re-encodes exactly" do
      "z" <> encoded = @kimbia_multibase
      compressed = Base.decode16!(@kimbia_compressed, case: :lower)
      uncompressed = Base.decode16!(@kimbia_uncompressed, case: :lower)

      assert <<0x80, 0x24, ^compressed::binary-size(33)>> = Base58.decode!(encoded)
      assert {:ok, ^compressed} = P256.from_multibase(@kimbia_multibase)
      assert {:ok, ^uncompressed} = P256.decompress(compressed)
      assert P256.compress(uncompressed) == compressed
      assert P256.public_key_multibase(compressed) == @kimbia_multibase
      assert P256.did_key(compressed) == "did:key:" <> @kimbia_multibase
      assert P256.from_did_key("did:key:" <> @kimbia_multibase) == {:ok, compressed}
    end

    test "fixed P-256 key uses the 0x8024 multicodec and zDna base58btc encoding" do
      compressed = Base.decode16!(@es256_compressed, case: :lower)

      assert P256.public_from_private(@es256_private) == compressed
      assert P256.public_key_multibase(compressed) == @es256_multibase

      assert Base58.encode(<<0x80, 0x24>> <> compressed) ==
               binary_part(@es256_multibase, 1, byte_size(@es256_multibase) - 1)
    end

    test "ES256 signatures are low-S and verification accepts high-S" do
      payload = "atproto-space-interop"
      compressed = Base.decode16!(@es256_compressed, case: :lower)
      uncompressed = P256.uncompressed_public_from_private(@es256_private)
      <<r::256, s::256>> = signature = P256.sign(@es256_private, payload)

      assert s <= div(@group_order, 2)
      assert P256.verify(compressed, payload, signature)
      assert P256.verify(uncompressed, payload, signature)
      assert P256.verify(compressed, payload, <<r::256, @group_order - s::256>>)
      refute P256.verify(compressed, "tampered", signature)
    end
  end

  describe "RFC 9180 HPKE base export-only" do
    test "derive_key_pair/1 matches RFC 9180 Appendix A.3.1" do
      assert HPKE.derive_key_pair(@ikm_e) ==
               {Base.decode16!(@pk_e, case: :lower), Base.decode16!(@sk_e, case: :lower)}

      assert HPKE.derive_key_pair(@ikm_r) ==
               {Base.decode16!(@pk_r, case: :lower), Base.decode16!(@sk_r, case: :lower)}
    end

    test "deterministic sender/receiver export matches for compressed and uncompressed keys" do
      pk_r = Base.decode16!(@pk_r, case: :lower)
      sk_r = Base.decode16!(@sk_r, case: :lower)
      pk_e = Base.decode16!(@pk_e, case: :lower)
      mac = Base.decode16!(@atproto_mac_export, case: :lower)

      assert {:ok, ^pk_e, ^mac} =
               HPKE.send_export_base(pk_r, "atproto-mac", "", 32, ikm_e: @ikm_e)

      assert {:ok, ^pk_e, ^mac} =
               HPKE.send_export_base(P256.compress(pk_r), "atproto-mac", "", 32, ikm_e: @ikm_e)

      assert {:ok, ^mac} = HPKE.receive_export_base(pk_e, sk_r, "atproto-mac", "", 32)

      assert {:ok, ^mac} =
               HPKE.receive_export_base(P256.compress(pk_e), sk_r, "atproto-mac", "", 32)
    end
  end

  describe "RFC 9421 HTTP signatures" do
    test "canonical signature base is byte-exact" do
      message = http_message()

      assert {:ok, base} =
               HttpSig.build_signature_base(
                 @hmac_components,
                 [created: @now, keyid: "kid-1"],
                 message
               )

      assert base == @canonical_signature_base
    end

    test "HMAC-SHA256 signature vector verifies" do
      message = http_message()

      assert {:ok, signed} =
               HttpSig.sign(
                 "sig1",
                 @hmac_components,
                 [created: @now, keyid: "kid-1"],
                 message,
                 {:hmac_sha256, @hmac_key}
               )

      assert signed.signature_base == signed_hmac_base()
      assert signed.signature_input == @hmac_signature_input
      assert signed.signature == @hmac_signature

      resolver = fn %{alg: alg, keyid: keyid} ->
        assert alg == "hmac-sha256"
        assert keyid == "kid-1"
        {:ok, {:hmac_sha256, @hmac_key}}
      end

      assert {:ok, verified} =
               HttpSig.verify(signed.signature_input, signed.signature, message, resolver,
                 now: @now,
                 expected_alg: "hmac-sha256",
                 exact_components: @hmac_components
               )

      assert verified.label == "sig1"
    end
  end

  describe "Atproto-Space MAC headers" do
    setup do
      %{target: %{label: "sig1", keyid: @enc_did_key}, mac_key: @hmac_key}
    end

    test "commit MAC headers are deterministic and verify", %{target: target, mac_key: mac_key} do
      fields = commit_fields()

      assert {:ok, headers} =
               Mac.sign_commit_headers(fields, target,
                 mac_key: mac_key,
                 enc_did_key: @enc_did_key,
                 now: @now
               )

      assert headers == %{
               "atproto-space-commit" => @commit_header,
               "signature-input" => @commit_signature_input,
               "signature" => @commit_signature,
               "vary" => "Accept-Signature"
             }

      assert {:ok, parsed} =
               Mac.verify_commit_headers(headers, {:mac_key, mac_key}, now: @now)

      assert parsed == %{
               "space" => fields.space,
               "repo" => fields.repo,
               "rev" => fields.rev,
               "cid" => fields.cid,
               "space-rev" => fields.space_rev
             }
    end

    test "record MAC headers are deterministic and verify", %{target: target, mac_key: mac_key} do
      fields = record_fields()

      assert {:ok, headers} =
               Mac.sign_record_headers(fields, target,
                 mac_key: mac_key,
                 enc_did_key: @enc_did_key,
                 now: @now
               )

      assert headers == %{
               "atproto-space-record" => @record_header,
               "signature-input" => @record_signature_input,
               "signature" => @record_signature,
               "vary" => "Accept-Signature"
             }

      assert {:ok, parsed} =
               Mac.verify_record_headers(headers, {:mac_key, mac_key}, now: @now)

      assert parsed == %{
               "uri" => fields.uri,
               "cid" => fields.cid,
               "rev" => fields.rev
             }
    end
  end

  describe "DASL STAR framing" do
    test "atproto-space-repo archive is byte-exact and stream_encode/2 agrees" do
      header = repo_header()
      entries = repo_entries()

      assert {:ok, archive} = Star.encode(header, entries)
      assert Base.encode16(archive, case: :lower) == @repo_archive_hex

      assert header |> Star.stream_encode(entries) |> Enum.to_list() |> IO.iodata_to_binary() ==
               archive

      assert archive ==
               star_frame_vector(<<0xA0, 0x01>>, @repo_header_cbor_hex, @repo_entry_cbor_hex)

      assert <<0x2A, 0x6C, 0x01, 0x00, rest::binary>> = archive
      assert {160, after_varint} = Varint.decode(rest)
      assert Base.encode16(Varint.encode(160), case: :lower) == "a001"

      assert Base.encode16(binary_part(after_varint, 0, 160), case: :lower) ==
               @repo_header_cbor_hex

      assert Base.encode16(binary_part(after_varint, 160, byte_size(after_varint) - 160),
               case: :lower
             ) ==
               @repo_entry_cbor_hex

      assert {:ok, %{header: ^header, entries: ^entries}} = Star.decode(archive)
    end

    test "atproto-space-meta archive is byte-exact and stream_encode/2 agrees" do
      header = meta_header()
      entries = meta_entries()

      assert {:ok, archive} = Star.encode(header, entries)
      assert Base.encode16(archive, case: :lower) == @meta_archive_hex

      assert header |> Star.stream_encode(entries) |> Enum.to_list() |> IO.iodata_to_binary() ==
               archive

      assert archive == star_frame_vector(<<0x78>>, @meta_header_cbor_hex, @meta_entry_cbor_hex)

      assert <<0x2A, 0x6C, 0x01, 0x00, rest::binary>> = archive
      assert {120, after_varint} = Varint.decode(rest)
      assert Base.encode16(Varint.encode(120), case: :lower) == "78"

      assert Base.encode16(binary_part(after_varint, 0, 120), case: :lower) ==
               @meta_header_cbor_hex

      assert Base.encode16(binary_part(after_varint, 120, byte_size(after_varint) - 120),
               case: :lower
             ) ==
               @meta_entry_cbor_hex

      assert {:ok, %{header: ^header, entries: ^entries}} = Star.decode(archive)
    end
  end

  defp blake3_input(0), do: <<>>

  defp blake3_input(length) when length > 0 do
    for i <- 0..(length - 1), into: <<>>, do: <<rem(i, 251)>>
  end

  defp add_record(state, {collection, rkey, cid}) do
    LtHash.add_record(state, collection, rkey, cid)
  end

  defp remove_record(state, {collection, rkey, cid}) do
    LtHash.remove_record(state, collection, rkey, cid)
  end

  defp http_message do
    %{
      method: "GET",
      authority: "example.com",
      path: "/xrpc/com.atproto.space.getLatestCommit",
      query: "?space=at%3Aspace",
      headers: %{"content-type" => "application/json"}
    }
  end

  defp signed_hmac_base do
    ~s|"@method": GET
"@authority": example.com
"@path": /xrpc/com.atproto.space.getLatestCommit
"@query": ?space=at%3Aspace
"content-type": application/json
"@signature-params": ("@method" "@authority" "@path" "@query" "content-type");created=1700000000;keyid="kid-1";alg="hmac-sha256"|
  end

  defp commit_fields do
    %{
      space: "at:space/did:plc:alice123/com.atproto.personalspace/space1",
      repo: "did:plc:writer123",
      rev: "3kcommit",
      cid: "bafyreif3sqaetw7kpkvb4p7tbcsypbe5ags3knoeom66o7go4lc2fzrtdm",
      space_rev: "3kspace"
    }
  end

  defp record_fields do
    %{
      uri:
        "at:space/did:plc:alice123/com.atproto.personalspace/space1/did:plc:writer123/app.bsky.feed.post/3kabc",
      cid: "bafyrecord123",
      rev: "3krecord"
    }
  end

  defp repo_header do
    %{
      "profile" => "atproto-space-repo",
      "version" => 1,
      "space" => "at:space/did:plc:alice123/com.atproto.personalspace/space1",
      "repo" => "did:plc:writer123",
      "rev" => "3kcommit",
      "commitCid" => "bafycommit"
    }
  end

  defp repo_entries do
    [
      %{
        "type" => "record",
        "collection" => "app.bsky.feed.post",
        "rkey" => "3kabc",
        "cid" => "bafyrecord123"
      }
    ]
  end

  defp meta_header do
    %{
      "profile" => "atproto-space-meta",
      "version" => 1,
      "space" => "at:space/did:plc:alice123/com.atproto.personalspace/space1",
      "spaceRev" => "3kspace"
    }
  end

  defp meta_entries do
    [
      %{
        "type" => "member",
        "did" => "did:plc:writer123",
        "read" => true,
        "write" => true
      }
    ]
  end

  defp star_frame_vector(varint, header_cbor_hex, entry_cbor_hex) do
    Star.magic() <>
      varint <>
      Base.decode16!(header_cbor_hex, case: :lower) <>
      Base.decode16!(entry_cbor_hex, case: :lower)
  end
end
