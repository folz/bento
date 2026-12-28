defmodule Bento.MetainfoTest do
  use ExUnit.Case, async: true

  doctest Bento.Metainfo

  alias Bento.Metainfo
  alias Bento.MetainfoError
  alias Bento.Metainfo.Torrent

  test "invalid torrent file raises an error" do
    assert_raise MetainfoError, fn -> Bento.torrent!("d3:foo3:bare") end
  end

  @v2_info %{
    "file tree" => %{"x" => %{"" => %{"length" => 1, "pieces root" => <<0::256>>}}},
    "meta version" => 2,
    "name" => "x",
    "piece length" => 16_384
  }

  test "v2-only torrent file is reported as unsupported" do
    data = Bento.encode!(%{"info" => @v2_info})
    message = "v2-only torrents are not supported"

    assert Bento.torrent(data) == {:error, message}
    assert_raise MetainfoError, message, fn -> Bento.torrent!(data) end
  end

  test "v1 part of a hybrid torrent file is decoded" do
    info = Map.merge(@v2_info, %{"length" => 1, "pieces" => <<0::160>>})
    torrent = Bento.torrent!(Bento.encode!(%{"info" => info}))

    assert %Metainfo.SingleFile{length: 1, pieces: <<0::160>>} = torrent.info
  end

  test "torrent file that is not properly v2-only is invalid, not unsupported" do
    for info <- [
          Map.delete(@v2_info, "meta version"),
          Map.put(@v2_info, "meta version", 1),
          Map.put(@v2_info, "meta version", "2"),
          Map.delete(@v2_info, "file tree"),
          Map.put(@v2_info, "file tree", "x"),
          Map.put(@v2_info, "pieces", <<0::160>>)
        ] do
      assert Bento.torrent(Bento.encode!(%{"info" => info})) ==
               {:error, "Invalid metainfo file: missing info.files or info.length"}
    end
  end

  test "hybrid torrent file without pieces is not reported as v2-only" do
    for v1 <- [%{"length" => 1}, %{"files" => [%{"length" => 1, "path" => ["x"]}]}] do
      data = Bento.encode!(%{"info" => Map.merge(@v2_info, v1)})
      refute Bento.torrent(data) == {:error, "v2-only torrents are not supported"}
    end
  end

  @single_file File.read!(Path.expand("./test/_data/ubuntu-14.04.4-desktop-amd64.iso.torrent"))

  test "valid torrent file (single) is decoded" do
    torrent = Bento.torrent!(@single_file)
    assert is_struct(torrent, Torrent)
    assert torrent.announce == "http://torrent.ubuntu.com:6969/announce"
    assert torrent.info.length == 1_069_547_520

    assert torrent."creation date" == ~U[2016-02-18 20:12:51Z]
  end

  @multi_file File.read!(Path.expand("./test/_data/huck_finn_librivox_archive.torrent"))

  test "valid torrent file (multi) is decoded" do
    torrent = Bento.torrent!(@multi_file)
    assert is_struct(torrent, Torrent)
    assert torrent.announce == "http://bt1.archive.org:6969/announce"

    assert torrent."creation date" == ~U[2016-01-01 17:44:59Z]

    assert length(torrent.info.files) == 321
    assert List.first(torrent.info.files).path == ["AdventuresOfHuckleberryFinn_librivox.m4b"]
    assert List.first(torrent.info.files).length == 309_931_842
  end

  test "fields missing from the file are nil" do
    info = %{"length" => 1, "name" => "x", "piece length" => 16_384, "pieces" => <<0::160>>}
    data = Bento.encode!(%{"info" => info})
    torrent = Bento.torrent!(data)

    assert Bento.torrent(data) == {:ok, torrent}
    assert %{torrent | info: nil} == %Torrent{}
    assert torrent."announce-list" == nil
    assert torrent."creation date" == nil

    # What used to be the defaults are values a file can have.
    data = Bento.encode!(%{"announce-list" => [[]], "creation date" => 0, "info" => info})
    torrent = Bento.torrent!(data)

    assert Bento.torrent(data) == {:ok, torrent}
    assert torrent."announce-list" == [[]]
    assert torrent."creation date" == ~U[1970-01-01 00:00:00Z]
  end

  test "creation date is only converted if it is a valid time" do
    info = %{"length" => 1, "name" => "x", "piece length" => 16_384, "pieces" => <<0::160>>}

    for {date, expected} <- [
          {253_402_300_799, ~U[9999-12-31 23:59:59Z]},
          {253_402_300_800, 253_402_300_800},
          {"2016-02-18", "2016-02-18"},
          {%{"year" => 2016}, %{"year" => 2016}}
        ] do
      data = Bento.encode!(%{"creation date" => date, "info" => info})

      assert Bento.torrent!(data)."creation date" == expected
      assert {:ok, %Torrent{"creation date": ^expected}} = Bento.torrent(data)
      assert Bento.decode!(data, as: %Torrent{}) == %Torrent{info: info, "creation date": date}
    end
  end

  test "encoding a torrent leaves out what the file did not have" do
    names = %{"name" => "x", "piece length" => 16_384, "pieces" => <<0::160>>}
    files = [%{"length" => 1, "path" => ["a"]}, %{"length" => 0, "path" => ["b"]}]

    for info <- [Map.put(names, "length", 1), Map.put(names, "files", files)] do
      torrent = Bento.torrent!(Bento.encode!(%{"announce" => "udp://a", "info" => info}))
      encoded = Bento.encode!(torrent)

      # The default of `private` is not nil.
      info = Map.put(info, "private", 0)
      assert Bento.decode!(encoded) == %{"announce" => "udp://a", "info" => info}
      assert Bento.torrent!(encoded) == torrent
    end
  end

  test "encoding a torrent writes the keys that it has, not the fields of the struct" do
    info = Map.put(%Metainfo.SingleFile{length: 1, private: false}, :source, "s")
    torrent = %Torrent{info: info} |> Map.put(:"url-list", ["http://a"]) |> Map.delete(:comment)

    # Only nil is left out.
    assert Bento.decode!(Bento.encode!(torrent)) == %{
             "info" => %{"length" => 1, "private" => "false", "source" => "s"},
             "url-list" => ["http://a"]
           }
  end

  test "encoding a torrent only leaves out nil in files that are plain maps" do
    ordered = Bento.decode!("d4:pathl1:ae6:lengthi1ee", dicts: :ordered)
    info = %Metainfo.MultiFile{files: [ordered, %{length: 2, path: nil}]}

    assert Bento.encode!(info) ==
             "d5:filesld4:pathl1:ae6:lengthi1eed6:lengthi2eee7:privatei0ee"
  end

  # Some clients write nonstandard "name.utf-8"/"path.utf-8" keys; see issue #14.
  test "torrent file (single) with .utf-8 keys is decoded" do
    data =
      Bento.encode!(%{
        "announce" => "http://tracker.example.com/announce",
        "info" => %{
          "length" => 42,
          # "café.txt" in Latin-1, not valid UTF-8
          "name" => <<"caf", 0xE9, ".txt">>,
          "name.utf-8" => "café.txt",
          "piece length" => 16_384,
          "pieces" => <<0::160>>
        }
      })

    torrent = Bento.torrent!(data)
    assert torrent.info.name == <<"caf", 0xE9, ".txt">>
    assert torrent.info."name.utf-8" == "café.txt"
  end

  test "torrent file (multi) with .utf-8 keys is decoded" do
    data =
      Bento.encode!(%{
        "announce" => "http://tracker.example.com/announce",
        "info" => %{
          "files" => [
            %{
              "length" => 12,
              "path" => ["dir", <<"caf", 0xE9, ".txt">>],
              "path.utf-8" => ["dir", "café.txt"]
            }
          ],
          "name" => <<"f", 0xF6, "lder">>,
          "name.utf-8" => "földer",
          "piece length" => 16_384,
          "pieces" => <<0::160>>
        }
      })

    torrent = Bento.torrent!(data)
    assert torrent.info."name.utf-8" == "földer"

    file = List.first(torrent.info.files)
    assert file.path == ["dir", <<"caf", 0xE9, ".txt">>]
    assert file."path.utf-8" == ["dir", "café.txt"]
  end

  describe "info_hash/1" do
    test "computes the v1 info-hash of real torrent files" do
      assert {:ok, hash} = Metainfo.info_hash(@single_file)
      assert Base.encode16(hash, case: :lower) == "33395da120c9a4758e896ded4dec5f2495c9973f"

      assert Metainfo.info_hash!(@multi_file) |> Base.encode16(case: :lower) ==
               "a40d3a5b3e9f32a1f5540875e2188f6b7709fc58"
    end

    test "hashes the exact original bytes, even for non-canonical files" do
      # Unsorted keys inside the info dictionary: the hash must cover the
      # bytes as they appear in the file, not a canonical re-encoding.
      info = "d6:pieces20:#{<<0::160>>}4:name1:x6:lengthi1ee"
      data = "d4:info#{info}e"

      assert Metainfo.info_hash!(data) == :crypto.hash(:sha, info)
    end

    test "returns errors for invalid or v2-only metainfo" do
      assert {:error, %Bento.SyntaxError{}} = Metainfo.info_hash("garbage")
      assert {:error, "Invalid metainfo file: not a dictionary"} = Metainfo.info_hash("le")
      assert {:error, "Invalid metainfo file: missing info dictionary"} = Metainfo.info_hash("de")

      assert {:error, "Invalid metainfo file: info is not a dictionary"} =
               Metainfo.info_hash("d4:infoi42ee")

      v2_only = Bento.encode!(%{"info" => %{"meta version" => 2, "name" => "x"}})
      assert {:error, "Not a v1 torrent:" <> _} = Metainfo.info_hash(v2_only)
    end

    test "rejects duplicate info dictionaries" do
      info = "d6:lengthi1e4:name1:x6:pieces20:#{<<0::160>>}e"
      data = "d4:info#{info}4:info#{info}e"

      assert {:error, "Invalid metainfo file: duplicate info dictionary"} =
               Metainfo.info_hash(data)
    end

    test "info_hash!/1 raises on error" do
      assert_raise MetainfoError, fn -> Metainfo.info_hash!("de") end
      assert_raise Bento.SyntaxError, fn -> Metainfo.info_hash!("garbage") end
    end
  end

  describe "info_hash_v2/1" do
    test "computes the v2 info-hash of a BEP-52 torrent" do
      info = %{
        "file tree" => %{"x" => %{"" => %{"length" => 1, "pieces root" => <<0::256>>}}},
        "meta version" => 2,
        "name" => "x",
        "piece length" => 16_384
      }

      data = Bento.encode!(%{"info" => info})

      assert {:ok, hash} = Metainfo.info_hash_v2(data)
      assert hash == :crypto.hash(:sha256, Bento.encode!(info))
      assert Metainfo.info_hash_v2!(data) == hash
    end

    test "returns an error for v1 torrents" do
      assert {:error, "Not a v2 torrent:" <> _} = Metainfo.info_hash_v2(@single_file)
      assert_raise MetainfoError, fn -> Metainfo.info_hash_v2!(@single_file) end
    end
  end

  # BEP-52 wants this checked before the other keys of the info dictionary.
  test "torrents of a newer meta version are refused as such" do
    single = %{"length" => 1, "name" => "x", "piece length" => 16_384, "pieces" => <<0::160>>}
    files = [%{"length" => 1, "path" => ["a"]}]
    multi = single |> Map.delete("length") |> Map.put("files", files)
    nines = &String.duplicate("9", &1)

    for {version, shown} <- [
          {"3", "3"},
          {nines.(32), nines.(32)},
          {nines.(33), nines.(32) <> "..."},
          {nines.(1024), nines.(32) <> "..."}
        ],
        info <- [%{}, single, multi] do
      info = Map.put(info, "meta version", String.to_integer(version))
      data = Bento.encode!(%{"info" => info})
      message = "Unsupported metainfo file: meta version #{shown}"

      assert Bento.torrent(data) == {:error, message}
      assert Metainfo.info_hash(data) == {:error, message}
      assert Metainfo.info_hash_v2(data) == {:error, message}
      assert Bento.magnet(data) == {:error, %Bento.MagnetError{message: message}}
    end
  end

  test "only an integer above 2 is a newer meta version" do
    v1 = %{"length" => 1, "name" => "x", "piece length" => 16_384, "pieces" => <<0::160>>}

    for version <- [-3, 0, 1, 2, "3", [3]] do
      data = Bento.encode!(%{"info" => Map.put(v1, "meta version", version)})

      assert {:ok, _} = Bento.torrent(data)
      assert {:ok, _} = Metainfo.info_hash(data)
      assert {:ok, _} = Bento.magnet(data)
    end
  end

  test "unknown metainfo keys are allowed and ignored" do
    data =
      Bento.encode!(%{
        "announce" => "http://tracker.example.com/announce",
        "publisher" => "nobody",
        "info" => %{
          "length" => 42,
          "name" => "file.txt",
          "name.weird" => "file.txt",
          "piece length" => 16_384,
          "pieces" => <<0::160>>
        }
      })

    torrent = Bento.torrent!(data)
    assert torrent.info.name == "file.txt"
    refute Map.has_key?(torrent, :publisher)
    refute Map.has_key?(torrent.info, :"name.weird")
  end

  describe "torrent/1 checks the info dictionary" do
    @single %{"length" => 1, "name" => "x", "piece length" => 16_384, "pieces" => <<0::160>>}

    defp multi(files), do: @single |> Map.delete("length") |> Map.put("files", files)

    test "and names the rule of BEP-3 it breaks" do
      for {rule, infos} <- [
            {"info.name must be a string",
             [
               Map.delete(@single, "name"),
               %{@single | "name" => 5},
               @single |> Map.delete("name") |> Map.put("name.utf-8", "x")
             ]},
            {"info.\"piece length\" must be a positive integer",
             [
               Map.delete(@single, "piece length"),
               %{@single | "piece length" => 0},
               %{@single | "piece length" => -16_384},
               %{@single | "piece length" => "16384"}
             ]},
            {"info.pieces must be a string",
             [
               Map.delete(@single, "pieces"),
               %{@single | "pieces" => 5},
               # BEP-30
               @single |> Map.delete("pieces") |> Map.put("root hash", <<0::160>>)
             ]},
            {"info.pieces must have a 20-byte hash for each piece",
             [
               %{@single | "pieces" => ""},
               %{@single | "pieces" => <<0::152>>},
               %{@single | "pieces" => <<0::320>>},
               %{@single | "length" => 16_385},
               multi([%{"length" => 16_384, "path" => ["a"]}, %{"length" => 1, "path" => ["b"]}])
             ]},
            {"info must not have both files and length",
             [Map.put(@single, "files", [%{"length" => 1, "path" => ["a"]}])]},
            {"info.length must be a non-negative integer",
             [%{@single | "length" => -1}, %{@single | "length" => "1"}]},
            {"info.files must be a list of dictionaries",
             [multi(%{}), multi(["a"]), multi([%{"length" => 1, "path" => ["a"]}, "b"])]},
            {"the length of a file must be a non-negative integer",
             [
               multi([%{"path" => ["a"]}]),
               multi([%{"length" => -1, "path" => ["a"]}]),
               multi([%{"attr" => "p", "path" => ["a"]}]),
               multi([%{"attr" => "l", "length" => -1, "path" => ["a"]}]),
               multi([%{"length" => 1, "path" => ["a"]}, %{"path" => ["b"]}])
             ]},
            {"the path of a file must be a non-empty list of strings",
             [
               multi([%{"length" => 1}]),
               multi([%{"length" => 1, "path" => []}]),
               multi([%{"length" => 1, "path" => "a"}]),
               multi([%{"length" => 1, "path" => ["a", 1]}]),
               multi([%{"attr" => "l", "length" => 1}]),
               multi([%{"attr" => "p", "length" => 1, "path" => []}]),
               multi([%{"length" => 1, "path.utf-8" => ["a"]}]),
               multi([%{"length" => 1, "path" => ["a"]}, %{"length" => 0}])
             ]}
          ],
          info <- infos do
        data = Bento.encode!(%{"info" => info})
        message = "Invalid metainfo file: " <> rule

        assert Bento.torrent(data) == {:error, message}
        assert_raise MetainfoError, message, fn -> Bento.torrent!(data) end
      end
    end

    test "but accepts what BEP-3 does not forbid, and what BEP-47 allows" do
      for info <- [
            %{@single | "length" => 0, "pieces" => ""},
            %{@single | "length" => 16_384},
            %{@single | "length" => 16_385, "pieces" => <<0::320>>},
            %{@single | "name" => <<"caf", 0xE9>>},
            %{@single | "name" => ""},
            %{@single | "piece length" => 3},
            %{multi([]) | "pieces" => ""},
            multi([%{"length" => 1, "path" => ["", "a"]}, %{"attr" => "l", "path" => ["b"]}]),
            multi([
              %{"length" => 1, "path" => [<<"caf", 0xE9>>]},
              %{"attr" => "p", "length" => 16_383},
              %{"attr" => "l", "path" => ["b"], "symlink path" => ["a"]}
            ])
          ] do
        assert {:ok, %Torrent{}} = Bento.torrent(Bento.encode!(%{"info" => info}))
      end
    end

    test "and counts padding files towards the pieces, but not symlinks" do
      info =
        multi([
          %{"length" => 1, "path" => ["a"]},
          %{"attr" => "hp", "length" => 16_383},
          %{"attr" => "lx", "length" => 99_999, "path" => ["b"], "symlink path" => ["a"]},
          # Neither has a valid attr, so these are files like any other.
          %{"attr" => 5, "length" => 1, "path" => ["c"]},
          %{"attr" => "LP", "length" => 16_384, "path" => ["d"]}
        ])

      for {pieces, valid?} <- [{1, false}, {2, false}, {3, true}, {4, false}, {9, false}] do
        info = %{info | "pieces" => :binary.copy(<<0::160>>, pieces)}
        assert match?({:ok, _}, Bento.torrent(Bento.encode!(%{"info" => info}))) == valid?
      end
    end
  end
end
