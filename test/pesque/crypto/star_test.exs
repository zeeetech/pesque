defmodule Pesque.Crypto.StarTest do
  use ExUnit.Case, async: true

  alias Pesque.CBOR
  alias Pesque.Crypto.Star
  alias Pesque.Varint

  @magic <<0x2A, 0x6C, 0x01, 0x00>>

  describe "format constants" do
    test "magic/0 is the four DASL STAR bytes" do
      assert Star.magic() == <<0x2A, 0x6C, 0x01, 0x00>>
    end

    test "content type and profiles" do
      assert Star.content_type() == "application/vnd.dasl.star"
      assert Star.repo_profile() == "atproto-space-repo"
      assert Star.meta_profile() == "atproto-space-meta"
    end
  end

  describe "generic encode/decode" do
    test "round trips an archive with no entries" do
      header = %{"profile" => "test-profile", "version" => 1}

      assert {:ok, archive} = Star.encode(header, [])
      assert <<@magic, rest::binary>> = archive
      assert rest == frame(header)

      assert {:ok, %{header: ^header, entries: []}} = Star.decode(archive)
    end

    test "defaults a missing version to 1" do
      header = %{"profile" => "test-profile"}

      assert {:ok, archive} = Star.encode(header, [])

      assert {:ok, %{header: %{"profile" => "test-profile", "version" => 1}, entries: []}} =
               Star.decode(archive)
    end

    test "round trips multiple entries including binary payloads" do
      header = %{"profile" => "test-profile", "version" => 1}

      entries = [
        %{"type" => "text", "n" => 1},
        %{"type" => "bytes", "payload" => %CBOR.Bytes{data: <<0, 1, 255>>}},
        %{"type" => "nested", "map" => %{"a" => "b"}}
      ]

      assert {:ok, archive} = Star.encode(header, entries)
      assert {:ok, %{header: ^header, entries: ^entries}} = Star.decode(archive)
    end

    test "round trips frames whose lengths need a multi-byte varint" do
      header = %{"profile" => "test-profile", "version" => 1}
      entry = %{"payload" => %CBOR.Bytes{data: :binary.copy(<<0xCD>>, 300)}}

      assert {:ok, archive} = Star.encode(header, [entry])
      assert {:ok, %{header: ^header, entries: [^entry]}} = Star.decode(archive)
    end

    test "stream_encode/2 yields exactly the magic, header frame and entry frames" do
      header = %{"profile" => "test-profile", "version" => 1}
      entries = [%{"n" => 1}, %{"payload" => %CBOR.Bytes{data: <<0, 1>>}}]

      chunks = Enum.to_list(Star.stream_encode(header, entries))

      assert chunks == [@magic, frame(header) | Enum.map(entries, &frame/1)]
      assert IO.iodata_to_binary(chunks) == Star.encode!(header, entries)
    end

    test "stream_encode/2 only pulls entries as the stream is consumed" do
      parent = self()

      entries =
        Stream.map([%{"n" => 1}], fn entry ->
          send(parent, :pulled)
          entry
        end)

      stream = Star.stream_encode(%{"profile" => "test-profile"}, entries)

      refute_received :pulled

      assert [@magic, _header_frame] = Enum.take(stream, 2)
      refute_received :pulled

      assert [_entry_frame] = Enum.drop(stream, 2)
      assert_received :pulled
    end

    test "stream_decode/2 validates the header and yields entries" do
      header = %{"profile" => "test-profile", "version" => 1}
      entries = [%{"n" => 1}, %{"payload" => %CBOR.Bytes{data: <<9, 8>>}}]
      archive = Star.encode!(header, entries)

      assert {:ok, ^header, stream} = Star.stream_decode(archive)
      assert Enum.to_list(stream) == Enum.map(entries, &{:ok, &1})
    end

    test "stream_decode/2 yields no entries for a header-only archive" do
      header = %{"profile" => "test-profile", "version" => 1}
      archive = Star.encode!(header, [])

      assert {:ok, ^header, stream} = Star.stream_decode(archive)
      assert Enum.to_list(stream) == []
    end

    test "stream_decode/2 yields an error at the first malformed frame" do
      header = %{"profile" => "test-profile", "version" => 1}
      archive = @magic <> frame(header) <> <<0x01, 0xFF>>

      assert {:ok, ^header, stream} = Star.stream_decode(archive)
      assert Enum.to_list(stream) == [{:error, :invalid_archive}]
    end
  end

  describe "malformed archives" do
    setup do
      %{header: %{"profile" => "test-profile", "version" => 1}}
    end

    test "rejects the wrong magic" do
      archive = Star.encode!(%{"profile" => "test-profile"}, [])
      <<_magic::binary-size(4), rest::binary>> = archive

      assert Star.decode(<<0, 0, 0, 0>> <> rest) == {:error, :invalid_archive}
    end

    test "rejects an empty binary" do
      assert Star.decode(<<>>) == {:error, :invalid_archive}
    end

    test "rejects a truncated varint" do
      assert Star.decode(@magic <> <<0x80>>) == {:error, :invalid_archive}
    end

    test "rejects an oversized varint" do
      varint = :binary.copy(<<0xFF>>, 10) <> <<0x00>>

      assert Star.decode(@magic <> varint) == {:error, :invalid_archive}
    end

    test "rejects a non-canonical varint" do
      header = CBOR.encode(%{"profile" => "test-profile", "version" => 1})
      non_canonical = <<0x80 + byte_size(header), 0x00>> <> header

      assert Star.decode(@magic <> non_canonical) == {:error, :invalid_archive}
    end

    test "rejects a truncated frame" do
      assert Star.decode(@magic <> <<0x05, 0xA0>>) == {:error, :invalid_archive}
    end

    test "rejects a frame larger than max_frame_bytes" do
      frame = Varint.encode(64) <> :binary.copy(<<0>>, 64)

      assert Star.decode(@magic <> frame, max_frame_bytes: 8) == {:error, :invalid_archive}
    end

    test "rejects invalid CBOR" do
      assert Star.decode(@magic <> <<0x01, 0xFF>>) == {:error, :invalid_archive}
    end

    test "rejects an entry frame whose CBOR is not a map", %{header: header} do
      archive = @magic <> frame(header) <> frame(1)

      assert Star.decode(archive) == {:error, :invalid_archive}
    end

    test "rejects trailing truncated bytes", %{header: header} do
      archive = Star.encode!(header, [%{"n" => 1}])

      assert Star.decode(archive <> <<0x80>>) == {:error, :invalid_archive}
    end

    test "rejects a truncated final entry frame", %{header: header} do
      archive = Star.encode!(header, [%{"n" => 1}])
      truncated = binary_part(archive, 0, byte_size(archive) - 1)

      assert Star.decode(truncated) == {:error, :invalid_archive}
    end
  end

  describe "space repo profile" do
    test "round trips header, commit, records and blobs" do
      meta = %{
        space: "at://did:plc:space/app.bsky.space/main",
        repo: "did:plc:writer",
        rev: "3kabc",
        commit_cid: "bafycommit",
        space_rev: "3kspace"
      }

      commit = %{cid: "bafycommit", cbor: <<0xA0, 0x00>>}

      records = [
        %{
          collection: "app.bsky.feed.post",
          rkey: "3abc",
          cid: "bafyrecord1",
          value_cbor: <<0xA1, 0x01, 0x02>>,
          rev: "3kabc"
        },
        %{
          collection: "app.bsky.feed.like",
          rkey: "3def",
          cid: "bafyrecord2",
          value_cbor: <<0xA0>>,
          rev: nil
        }
      ]

      blobs = [%{cid: "bafyblob", bytes: <<0, 1, 2, 3>>, mime_type: "image/png"}]

      assert {:ok, archive} = Star.encode_space_repo(meta, commit, records, blobs)
      assert {:ok, %{header: header}} = Star.decode(archive)

      assert header == %{
               "profile" => "atproto-space-repo",
               "version" => 1,
               "space" => meta.space,
               "repo" => meta.repo,
               "rev" => meta.rev,
               "commitCid" => meta.commit_cid,
               "spaceRev" => meta.space_rev
             }

      assert {:ok, decoded} = Star.decode_space_repo(archive)
      assert decoded.space == meta.space
      assert decoded.repo == meta.repo
      assert decoded.rev == meta.rev
      assert decoded.commit_cid == meta.commit_cid
      assert decoded.space_rev == meta.space_rev
      assert decoded.commit == commit
      assert decoded.records == records
      assert decoded.blobs == blobs
    end

    test "allows a nil commit and nil revisions" do
      meta = %{space: "at://did:plc:space/app.bsky.space/main", repo: "did:plc:writer"}

      assert {:ok, archive} = Star.encode_space_repo(meta, nil, [])
      assert {:ok, decoded} = Star.decode_space_repo(archive)

      assert decoded.rev == nil
      assert decoded.commit_cid == nil
      assert decoded.space_rev == nil
      assert decoded.commit == nil
      assert decoded.records == []
      assert decoded.blobs == []
    end

    test "refuses a malformed record entry" do
      header = %{
        "profile" => "atproto-space-repo",
        "version" => 1,
        "space" => "at://did:plc:space/app.bsky.space/main",
        "repo" => "did:plc:writer"
      }

      archive =
        Star.encode!(header, [
          %{"type" => "record", "collection" => "app.bsky.feed.post", "cid" => "bafy"}
        ])

      assert Star.decode_space_repo(archive) == {:error, :invalid_archive}
    end
  end

  describe "space meta profile" do
    test "round trips policy, members and writers" do
      space_uri = "at://did:plc:space/app.bsky.space/main"
      policy = %{"read" => true, "write" => true, "admin" => false}

      space_info = %{
        policy: policy,
        space_rev: "3kspace",
        created_at: "2026-01-01T00:00:00.000Z",
        updated_at: "2026-01-02T00:00:00.000Z"
      }

      members = [
        %{did: "did:plc:alice", can_read: true, can_write: false, can_admin: true},
        %{did: "did:plc:bob", read: true, write: true, admin: false}
      ]

      writers = [
        %{
          writer_did: "did:plc:alice",
          rev: "3k1",
          space_rev: "3kspace",
          commit_cid: "bafy1",
          commit_cbor: <<1, 2>>
        },
        %{
          writer_did: "did:plc:bob",
          rev: "3k2",
          space_rev: "3kspace",
          commit_cid: "bafy2"
        }
      ]

      assert {:ok, archive} =
               Star.encode_space_meta(
                 %{space: space_uri, space_rev: "3kspace"},
                 space_info,
                 members,
                 writers
               )

      assert {:ok, %{header: header}} = Star.decode(archive)

      assert header == %{
               "profile" => "atproto-space-meta",
               "version" => 1,
               "space" => space_uri,
               "spaceRev" => "3kspace"
             }

      assert {:ok, decoded} = Star.decode_space_meta(archive)
      assert decoded.space == space_uri
      assert decoded.space_rev == "3kspace"
      assert decoded.space_info == space_info

      assert decoded.members == [
               %{did: "did:plc:alice", can_read: true, can_write: false, can_admin: true},
               %{did: "did:plc:bob", can_read: true, can_write: true, can_admin: false}
             ]

      assert decoded.writers == [
               %{
                 writer_did: "did:plc:alice",
                 rev: "3k1",
                 space_rev: "3kspace",
                 commit_cid: "bafy1",
                 commit_cbor: <<1, 2>>
               },
               %{
                 writer_did: "did:plc:bob",
                 rev: "3k2",
                 space_rev: "3kspace",
                 commit_cid: "bafy2"
               }
             ]
    end

    test "refuses a meta archive without a space entry" do
      header = %{
        "profile" => "atproto-space-meta",
        "version" => 1,
        "space" => "at://did:plc:space/app.bsky.space/main"
      }

      archive =
        Star.encode!(header, [
          %{"type" => "member", "did" => "did:plc:alice", "read" => true, "write" => false}
        ])

      assert Star.decode_space_meta(archive) == {:error, :invalid_archive}
    end

    test "refuses a space entry whose policy is not a map" do
      header = %{
        "profile" => "atproto-space-meta",
        "version" => 1,
        "space" => "at://did:plc:space/app.bsky.space/main"
      }

      archive = Star.encode!(header, [%{"type" => "space", "policy" => "nope"}])

      assert Star.decode_space_meta(archive) == {:error, :invalid_archive}
    end
  end

  describe "profile mismatch" do
    test "decode_space_repo/2 refuses a meta archive" do
      assert {:ok, archive} =
               Star.encode_space_meta(
                 %{space: "at://did:plc:space/app.bsky.space/main"},
                 %{policy: %{"read" => true}},
                 []
               )

      assert Star.decode_space_repo(archive) == {:error, :invalid_archive}
    end

    test "decode_space_meta/2 refuses a repo archive" do
      assert {:ok, archive} =
               Star.encode_space_repo(
                 %{space: "at://did:plc:space/app.bsky.space/main", repo: "did:plc:writer"},
                 nil,
                 []
               )

      assert Star.decode_space_meta(archive) == {:error, :invalid_archive}
    end
  end

  defp frame(term) do
    payload = CBOR.encode(term)
    IO.iodata_to_binary([Varint.encode(byte_size(payload)), payload])
  end
end
