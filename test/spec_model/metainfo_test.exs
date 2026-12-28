Code.require_file("bep3_helper.exs", __DIR__)

defmodule Bento.SpecModel.MetainfoTest do
  @moduledoc """
  Checks how Bento reads torrent files against BEP-3's "metainfo files"
  section, BEP-47 and BEP-52.

  `torrents/0` combines valid, missing and broken values for every field
  BEP-3 defines, and `violations/1` names the rules each one breaks.

  Where Bento differs from the specifications on purpose, a test under
  "deliberate differences" says so. If one of those fails, CONFORMANCE.md needs
  a change as well.

  A test tagged `:spec_deviation` states what a specification requires where
  Bento does something else; see CONFORMANCE.md. It fails, and is excluded by
  default. Run them with `mix test --only spec_deviation`.
  """

  use ExUnit.Case, async: true

  alias Bento.Metainfo
  alias Bento.SpecModel.Bep3

  @file_a %{"length" => 1, "path" => ["a"]}
  @announce [:absent, "http://t/a", "", 5]
  @name [:absent, "x", 5, <<0xE9>>]
  @piece_length [:absent, 16_384, 1, 0, -1, "16384"]
  @pieces [:absent, <<0::160>>, "", <<0::152>>, 5]
  @length [:absent, 1, 0, -1, "1"]
  @files [
    :absent,
    [@file_a],
    [@file_a, %{"length" => 0, "path" => ["d", "b"]}],
    [],
    5,
    [5],
    [Map.delete(@file_a, "length")],
    [%{@file_a | "length" => -1}],
    [%{@file_a | "length" => "1"}],
    [Map.delete(@file_a, "path")],
    [%{@file_a | "path" => "a"}],
    [%{@file_a | "path" => [1]}],
    [%{@file_a | "path" => []}],
    [%{@file_a | "path" => [<<0xE9>>]}]
  ]

  @functions [
    &Bento.torrent/1,
    &Bento.magnet/1,
    &Metainfo.info_hash/1,
    &Metainfo.info_hash_v2/1
  ]

  # Files and directories of a v2 file tree, with their content length. The
  # hash of a file with a single block is that of its content.
  @root :crypto.hash(:sha256, "abc")
  @nodes %{
    file: {%{"" => %{"length" => 3, "pieces root" => @root}}, 3},
    empty_file: {%{"" => %{"length" => 0}}, 0},
    padding: {%{"" => %{"length" => 5, "attr" => "p", "pieces root" => @root}}, 0},
    symlink: {%{"" => %{"attr" => "l", "symlink path" => ["a"]}}, 0},
    empty_directory: {%{}, 0}
  }

  describe "torrent files" do
    # Bento does not check the tracker, which torrents can do without (BEP-5),
    # and accepts names that are not UTF-8, although BEP-3 allows neither.
    test "are accepted if they keep every rule, and only then" do
      {valid, invalid} =
        Enum.split_with(torrents(), &(violations(&1) -- [:announce, :text] == []))

      assert {length(valid), length(invalid)} == {96, 33_520}
      assert Enum.find(invalid, &match?({:ok, _}, torrent(&1))) == nil

      # Each of the 14 rules, except for those two, is the only one that some
      # torrents break.
      alone = for torrent <- invalid, [rule] <- [violations(torrent)], uniq: true, do: rule
      assert length(alone) == 12

      for %{"info" => info} = torrent <- valid do
        assert {:ok, decoded} = torrent(torrent)
        assert decoded.announce == torrent["announce"]
        assert decoded.info.name == info["name"]
        assert decoded.info."piece length" == info["piece length"]
        assert decoded.info.pieces == info["pieces"]

        case info do
          %{"length" => length} ->
            assert decoded.info.length == length

          %{"files" => files} ->
            assert Enum.map(decoded.info.files, &{&1.length, &1.path}) ==
                     Enum.map(files, &{&1["length"], &1["path"]})
        end
      end
    end

    # BEP-47: a padding file is like any other, except that it needs no path.
    # "The length of a symlink is always zero", whatever the torrent says.
    test "have a hash for each piece of their files" do
      file = &%{@file_a | "length" => &1}
      padding = %{"attr" => "p", "length" => 16_383}
      symlink = %{"attr" => "l", "path" => ["b"], "symlink path" => ["a"]}

      for {files, pieces} <- [
            {[file.(0)], 0},
            {[file.(16_384)], 1},
            {[file.(16_385)], 2},
            {[file.(16_383), file.(1)], 1},
            {[file.(16_384), file.(1), file.(16_384)], 3},
            {[file.(1), padding], 1},
            {[file.(1), padding, file.(1)], 2},
            {[file.(1), symlink], 1},
            {[file.(1), Map.put(symlink, "length", 16_384)], 1}
          ],
          count <- 0..4 do
        info = %{v1_info() | "files" => files, "pieces" => :binary.copy(<<0::160>>, count)}
        assert match?({:ok, _}, torrent(%{"info" => info})) == (count == pieces)
      end
    end

    # BEP-12: "If [...] the "announce-list" key is present, the client will
    # ignore the "announce" key and only use the URLs in "announce-list"".
    # BEP-19: "url-list" has "one or more URLs".
    test "give magnet links their trackers and web seeds, in order" do
      for {fields, trackers} <- [
            {%{}, []},
            {%{"announce" => "x"}, ["x"]},
            {%{"announce-list" => [["c"], ["b", "a"]]}, ["c", "b", "a"]},
            {%{"announce" => "x", "announce-list" => [["c"], ["b", "a"]]}, ["c", "b", "a"]}
          ],
          {urls, web_seeds} <- [{:absent, []}, {"w", ["w"]}, {["w", "v"], ["w", "v"]}] do
        torrent = Map.merge(fields, present(%{"info" => v1_info(), "url-list" => urls}))
        magnet = Bento.magnet!(Bento.encode!(torrent))
        assert {magnet.trackers, magnet.web_seeds} == {trackers, web_seeds}
      end
    end

    # BEP-3 does not mention repeated keys. For v1 torrents, libtorrent uses the
    # first value, too.
    test "give magnet links the first value of a repeated key" do
      info = "d6:lengthi3e6:lengthi4e4:name1:a4:name1:b6:pieces0:e"
      magnet = Bento.magnet!("d8:announce1:x8:announce1:y4:info#{info}e")
      assert {magnet.length, magnet.display_name, magnet.trackers} == {3, "a", ["x"]}
    end

    # BEP-12 gives a present "announce-list" precedence over "announce", so
    # its absence matters.
    test "have nil for fields that are absent" do
      fields = [
        {"announce", "a", "a"},
        {"announce-list", [["a"]], [["a"]]},
        {"comment", "a", "a"},
        {"created by", "a", "a"},
        {"creation date", 0, ~U[1970-01-01 00:00:00Z]},
        {"encoding", "a", "a"}
      ]

      assert {:ok, minimal} = torrent(%{"info" => v1_info()})

      for {key, value, decoded} <- fields, field = String.to_existing_atom(key) do
        assert {:ok, torrent} = torrent(%{"info" => v1_info(), key => value})
        assert Map.fetch!(torrent, field) == decoded
        assert Map.fetch!(minimal, field) == nil
      end
    end

    # BEP-52, "meta version": "Implementations must check this field first
    # and indicate that a torrent is of a newer version than they can handle
    # before performing other validations".
    test "of a newer meta version are refused as such" do
      newer = %{v2_info() | "meta version" => 3}

      for info <- [newer, Map.merge(v1_info(), newer), %{"meta version" => 3}],
          function <- @functions do
        assert {:error, error} = %{"info" => info} |> Bento.encode!() |> function.()
        message = if is_binary(error), do: error, else: Exception.message(error)
        assert message =~ "version 3"
      end

      # Only `torrent/1` requires sorted keys, and complains about those first.
      unsorted = "d4:infod4:name1:x12:meta versioni3eee"
      assert {:error, %Bento.MagnetError{message: message}} = Bento.magnet(unsorted)
      assert message =~ "version 3"
      assert Metainfo.info_hash(unsorted) == {:error, message}
      assert Metainfo.info_hash_v2(unsorted) == {:error, message}
      assert {:error, %Bento.SyntaxError{token: "meta version"}} = Bento.torrent(unsorted)
    end

    # BEP-3: "The info-hash must be the hash of the encoded form as found in
    # the .torrent file", which rules out re-encoding invalid files. Bento
    # does re-encode, so these files are out of order and repeat keys.
    test "are identified by hashes of the info dictionary's own bytes" do
      for {value, _} <- Bep3.words(Bep3.representatives(), 6, :any),
          key <- ["0:", "1:a", "1:z", "6:pieces"],
          info <- [
            "d" <> key <> value <> "6:pieces0:12:meta versioni2ee",
            "d12:meta versioni2e6:pieces0:" <> key <> value <> "e"
          ] do
        raw = "d4:info" <> info <> "1:b" <> value <> "1:a" <> value <> "e"
        assert info_bytes(raw) == info

        sha1 = :crypto.hash(:sha, info)
        sha256 = :crypto.hash(:sha256, info)
        assert Metainfo.info_hash(raw) == {:ok, sha1}
        assert Metainfo.info_hash_v2(raw) == {:ok, sha256}
        assert {:ok, %{info_hash: ^sha1, info_hash_v2: ^sha256}} = Bento.magnet(raw)
      end
    end

    test "never make Bento raise, whatever is in whichever field" do
      file = %{"attr" => "x", "length" => 1, "path" => ["a"], "path.utf-8" => ["a"]}
      names = %{"name" => "x", "name.utf-8" => "x", "piece length" => 1, "private" => 1}
      single = Map.merge(names, %{"length" => 1, "md5sum" => "x", "pieces" => ""})
      multi = Map.merge(names, %{"files" => [file], "pieces" => ""})
      v2 = Map.merge(names, %{"file tree" => %{"a" => %{"" => file}}, "meta version" => 2})

      fields = %{
        "announce" => "a",
        "announce-list" => [["a"]],
        "comment" => "a",
        "created by" => "a",
        "creation date" => 0,
        "encoding" => "a",
        "url-list" => ["a"]
      }

      torrents = [
        Map.put(fields, "info", multi),
        Map.put(fields, "info", v2),
        # "announce" and "name" are only used if these are missing.
        fields |> Map.delete("announce-list") |> Map.put("info", Map.delete(single, "name.utf-8"))
      ]

      # The last integers are the limits of DateTime and of `xl`.
      leaves =
        ["", "p", <<0xFF>>, -1, 0, 1] ++
          [-377_705_116_801, 253_402_300_800, 10 ** 20 - 1, 10 ** 20]

      containers = [[], %{}] ++ contain(leaves)
      values = leaves ++ containers ++ contain(containers)

      for torrent <- torrents, value <- values, changed <- replacements(torrent, value) do
        raw = Bento.encode!(changed)
        for function <- @functions, do: assert(elem(function.(raw), 0) in [:ok, :error])

        with {:ok, magnet} <- Bento.magnet(raw) do
          assert magnet |> to_string() |> Bento.Magnet.parse() == {:ok, magnet}
        end
      end
    end

    # BEP-47: "The length of a symlink is always zero ... clients
    # implementing with this BEP should not require their presence".
    test "with symlinks have the length of their other files" do
      symlink = %{"attr" => "l", "path" => ["b"], "symlink path" => ["a"]}
      torrent = %{"info" => %{v1_info() | "files" => [@file_a, symlink]}}
      assert Bento.magnet!(Bento.encode!(torrent)).length == 1
      assert {:ok, %{info: %{files: [%{length: 1}, %{length: nil}]}}} = torrent(torrent)
    end

    test "with a v2 file tree have the length of their files" do
      trees = file_trees(2, [:file, :empty_file, :padding, :symlink, :empty_directory])
      assert length(trees) == 210
      for {tree, length} <- trees, do: assert(magnet_length(tree) == length)

      # BEP-52: "it must not contain a zero-length key with a dictionary
      # containing a length key", and a file has no siblings.
      {file, _length} = @nodes.file
      assert magnet_length(file) == nil
      assert magnet_length(%{"a" => Map.put(file, "b", file)}) == nil
    end
  end

  describe "deliberate differences:" do
    # BEP-3: "All strings in a .torrent file that contains text must be UTF-8
    # encoded." BEP-47: a path "must not contain ".." elements".
    test "torrent/1 returns names and paths as they are" do
      for name <- ["..", "/", "a/b", "a\0b", <<0xFF>>] do
        info = %{v1_info() | "name" => name, "files" => [%{@file_a | "path" => [name, name]}]}

        assert {:ok, torrent} = torrent(%{"info" => info})
        assert torrent.info.name == name
        assert [%{path: [^name, ^name]}] = torrent.info.files
      end
    end

    # BEP-12 says that "announce" is ignored then.
    test "magnet/1 uses announce if announce-list has no URL" do
      for list <- [[], [[]], [[""]], ["a"], [5], [[5]], 5, "a", %{}] do
        torrent = %{"announce" => "x", "announce-list" => list, "info" => v1_info()}
        assert Bento.magnet!(Bento.encode!(torrent)).trackers == ["x"]
      end
    end

    # Numbers in magnet links have at most 20 digits.
    test "magnet/1 leaves out absurd lengths" do
      for {length, expected} <- [{10 ** 20 - 1, 10 ** 20 - 1}, {10 ** 20, nil}] do
        info = v1_info() |> Map.delete("files") |> Map.put("length", length)
        assert Bento.magnet!(Bento.encode!(%{"info" => info})).length == expected
      end
    end
  end

  describe "v2 torrents" do
    test "are refused by torrent/1, which only returns the v1 part of hybrids" do
      assert torrent(v2_torrent()) == {:error, "v2-only torrents are not supported"}

      v1 = %{
        "length" => 3,
        "name" => "x",
        "piece length" => 16_384,
        "pieces" => :crypto.hash(:sha, "abc")
      }

      hybrid = %{v2_torrent() | "info" => Map.merge(v2_info(), v1)}
      assert {:ok, _} = torrent(hybrid)
      assert torrent(hybrid) == torrent(%{"info" => v1})
    end

    @tag :spec_deviation
    test "are read by torrent/1" do
      assert {:ok, %{info: %{name: "x"}}} = torrent(v2_torrent())
    end
  end

  ## BEP-3's rules

  defp torrents do
    infos =
      for name <- @name,
          piece_length <- @piece_length,
          pieces <- @pieces,
          length <- @length,
          files <- @files do
        present(%{
          "name" => name,
          "piece length" => piece_length,
          "pieces" => pieces,
          "length" => length,
          "files" => files
        })
      end

    for announce <- @announce,
        info <- [:absent, 1, "x", [] | infos],
        do: present(%{"announce" => announce, "info" => info})
  end

  defp torrent(term), do: term |> Bento.encode!() |> Bento.torrent()

  defp present(fields), do: Map.reject(fields, fn {_key, value} -> value == :absent end)

  defp violations(torrent) do
    info = torrent["info"]

    broken(
      # "announce: The URL of the tracker."
      announce: is_binary(torrent["announce"]) and torrent["announce"] != "",
      # "info: This maps to a dictionary"
      info: is_map(info)
    ) ++ if(is_map(info), do: info_violations(info), else: [])
  end

  defp info_violations(info) do
    single? = Map.has_key?(info, "length")
    multi? = Map.has_key?(info, "files")
    list? = is_list(info["files"]) and Enum.all?(info["files"], &is_map/1)
    files = if list?, do: info["files"], else: []
    paths = for file <- files, path = file["path"], is_list(path), do: path

    broken(
      # "The name key maps to a UTF-8 encoded string"
      name: is_binary(info["name"]),
      # "piece length maps to the number of bytes in each piece"
      piece_length: is_integer(info["piece length"]) and info["piece length"] > 0,
      # "pieces maps to a string whose length is a multiple of 20"
      pieces: is_binary(info["pieces"]),
      pieces_multiple_of_20:
        not is_binary(info["pieces"]) or rem(byte_size(info["pieces"]), 20) == 0,
      # "There is also a key length or a key files, but not both or neither."
      length_xor_files: single? != multi?,
      # "length maps to the length of the file in bytes"
      length: not single? or byte_count?(info["length"]),
      # "files ... is a list of dictionaries"
      files: not multi? or list?,
      # "length - The length of the file, in bytes."
      file_length: Enum.all?(files, &byte_count?(&1["length"])),
      # "path - A list of UTF-8 encoded strings"
      file_path: length(paths) == length(files) and Enum.all?(List.flatten(paths), &is_binary/1),
      # "(a zero length list is an error case)"
      file_path_not_empty: [] not in paths,
      # "each of which is the SHA1 hash of the piece at the corresponding index"
      piece_count: piece_count_matches?(info, files),
      # "All strings in a .torrent file that contains text must be UTF-8 encoded."
      text:
        Enum.all?(List.flatten([info["name"] | paths]), &(not is_binary(&1) or String.valid?(&1)))
    )
  end

  defp broken(rules), do: for({rule, false} <- rules, do: rule)

  # Only asked of files where the sizes involved make sense.
  defp piece_count_matches?(info, files) do
    lengths =
      if Map.has_key?(info, "length"), do: [info["length"]], else: Enum.map(files, & &1["length"])

    size = info["piece length"]
    ambiguous? = Map.has_key?(info, "length") == Map.has_key?(info, "files")

    if ambiguous? or not is_binary(info["pieces"]) or not is_integer(size) or size <= 0 or
         not Enum.all?(lengths, &byte_count?/1) do
      true
    else
      pieces = div(Enum.sum(lengths) + size - 1, size)
      div(byte_size(info["pieces"]) + 19, 20) == pieces
    end
  end

  defp byte_count?(value), do: is_integer(value) and value >= 0

  defp contain(values) do
    for value <- values,
        container <- [[value], %{"" => value}, %{"length" => value}],
        do: container
  end

  # Every copy of a term in which `value` replaces one part, or all of it.
  defp replacements(term, value) do
    parts =
      case term do
        %{} ->
          for {key, item} <- term, part <- replacements(item, value), do: %{term | key => part}

        [item] ->
          for part <- replacements(item, value), do: [part]

        _ ->
          []
      end

    [value | parts]
  end

  # The bytes of the top-level "info" value, found by following the model
  # through the file rather than by decoding it.
  defp info_bytes(raw), do: info_bytes(raw, 0, Bep3.start(), nil)

  defp info_bytes(raw, offset, config, start) do
    case Bep3.step(config, :binary.at(raw, offset), :any) do
      {:value, [{:pair, "info", _}]} = next when start == nil ->
        info_bytes(raw, offset + 1, next, offset + 1)

      {:key, [{:dict, "info", _}]} when start != nil ->
        binary_part(raw, start, offset + 1 - start)

      next ->
        info_bytes(raw, offset + 1, next, start)
    end
  end

  ## BEP-52's file trees

  # Trees of up to `depth` levels and their content lengths: every directory
  # holds any node, alone or next to any of the simplest nodes.
  defp file_trees(depth, kinds) do
    leaves = Enum.map(kinds, &@nodes[&1])

    {_nodes, trees} =
      Enum.reduce(1..depth, {leaves, []}, fn _, {nodes, _} ->
        one = for {a, m} <- nodes, do: {%{"a" => a}, m}
        two = for {a, m} <- nodes, {b, n} <- leaves, do: {%{"a" => a, "b" => b}, m + n}
        {leaves ++ one ++ two, one ++ two}
      end)

    trees
  end

  defp magnet_length(tree) do
    info = %{v2_info() | "file tree" => tree}
    Bento.magnet!(Bento.encode!(%{"info" => info})).length
  end

  defp v1_info do
    %{
      "files" => [@file_a],
      "name" => "x",
      "piece length" => 16_384,
      "pieces" => <<0::160>>
    }
  end

  # BEP-52: only files larger than a piece have "piece layers", but the key has
  # to be there.
  defp v2_torrent, do: %{"info" => v2_info(), "piece layers" => %{}}

  defp v2_info do
    {file, _length} = @nodes.file

    %{
      "file tree" => %{"x" => file},
      "meta version" => 2,
      "name" => "x",
      "piece length" => 16_384
    }
  end
end
