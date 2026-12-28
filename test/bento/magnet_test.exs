defmodule Bento.MagnetTest do
  use ExUnit.Case, async: true

  doctest Bento.Magnet

  alias Bento.{Magnet, MagnetError}

  @hex "c12fe1c06bba254a9dc9f519b335aa7c1367a88a"
  @raw Base.decode16!(@hex, case: :lower)
  @base32 Base.encode32(@raw, padding: false)

  # The BEP-52 example info-hash.
  @v2_hex "caf1e1c30e81cb361b9ee167c4aa64228a7fa4fa9f6105232b28ad099f3a302e"
  @v2_raw Base.decode16!(@v2_hex, case: :lower)

  describe "parse/1" do
    test "parses a minimal magnet URI" do
      assert {:ok, magnet} = Magnet.parse("magnet:?xt=urn:btih:#{@hex}")
      assert magnet.info_hash == @raw
      assert magnet.info_hash_v2 == nil
      assert magnet.display_name == nil
      assert magnet.trackers == []
    end

    test "parses every supported parameter" do
      uri =
        "magnet:?xt=urn:btih:#{@hex}" <>
          "&dn=Example+%26+File" <>
          "&xl=123456789" <>
          "&tr=udp%3A%2F%2Ftracker.example.com%3A80" <>
          "&tr=http%3A%2F%2Fbackup.example.org%2Fannounce" <>
          "&ws=http%3A%2F%2Fmirror.example%2Ffile" <>
          "&as=http%3A%2F%2Fsource.example%2Ffile" <>
          "&xs=http%3A%2F%2Fcache.example%2Ffile.torrent" <>
          "&kt=red+hat&kt=linux" <>
          "&so=0,2,4-6" <>
          "&x.pe=192.0.2.7:6881&x.pe=%5B2001%3Adb8%3A%3A1%5D:6881"

      assert {:ok, magnet} = Magnet.parse(uri)
      assert magnet.info_hash == @raw
      assert magnet.display_name == "Example & File"
      assert magnet.length == 123_456_789

      assert magnet.trackers == [
               "udp://tracker.example.com:80",
               "http://backup.example.org/announce"
             ]

      assert magnet.web_seeds == ["http://mirror.example/file"]
      assert magnet.acceptable_sources == ["http://source.example/file"]
      assert magnet.exact_sources == ["http://cache.example/file.torrent"]
      assert magnet.keywords == ["red", "hat", "linux"]
      assert magnet.select_only == [0, 2, 4..6]
      assert magnet.peers == ["192.0.2.7:6881", "[2001:db8::1]:6881"]
    end

    test "accepts base32 info-hashes, uppercase and lowercase" do
      assert Magnet.parse!("magnet:?xt=urn:btih:#{@base32}").info_hash == @raw
      assert Magnet.parse!("magnet:?xt=urn:btih:#{String.downcase(@base32)}").info_hash == @raw
    end

    test "accepts uppercase hex info-hashes" do
      assert Magnet.parse!("magnet:?xt=urn:btih:#{String.upcase(@hex)}").info_hash == @raw
    end

    test "accepts case-insensitive scheme and URN prefix" do
      assert Magnet.parse!("MAGNET:?xt=URN:BTIH:#{@hex}").info_hash == @raw
    end

    test "parses v2 and hybrid exact topics" do
      assert {:ok, v2} = Magnet.parse("magnet:?xt=urn:btmh:1220#{@v2_hex}")
      assert v2.info_hash == nil
      assert v2.info_hash_v2 == @v2_raw

      assert {:ok, hybrid} =
               Magnet.parse("magnet:?xt=urn:btih:#{@hex}&xt=urn:btmh:1220#{@v2_hex}")

      assert hybrid.info_hash == @raw
      assert hybrid.info_hash_v2 == @v2_raw
    end

    test "treats numbered parameters as their base parameter" do
      assert {:ok, magnet} = Magnet.parse("magnet:?xt.1=urn:btih:#{@hex}&tr.1=a&tr.2=b")
      assert magnet.info_hash == @raw
      assert magnet.trackers == ["a", "b"]
    end

    test "ignores unknown parameters, empty values, and fragments" do
      uri = "magnet:?xt=urn:btih:#{@hex}&dn=&future=yes&&x=1#fragment&tr=gone"
      assert {:ok, magnet} = Magnet.parse(uri)
      assert magnet.info_hash == @raw
      assert magnet.display_name == nil
      assert magnet.trackers == []
    end

    test "trims surrounding whitespace" do
      assert {:ok, _} = Magnet.parse("  magnet:?xt=urn:btih:#{@hex}\n")
    end

    test "percent-decodes UTF-8 display names" do
      assert Magnet.parse!("magnet:?xt=urn:btih:#{@hex}&dn=caf%C3%A9").display_name == "café"
    end

    test "rejects non-magnet URIs" do
      for uri <- ["", "http://example.com/?xt=urn:btih:#{@hex}", "magnet:", "magnet"] do
        assert {:error, %MagnetError{message: "Not a magnet URI:" <> _}} = Magnet.parse(uri)
      end
    end

    test "rejects magnet URIs without an exact topic" do
      assert {:error, %MagnetError{message: "Missing exact topic:" <> _}} =
               Magnet.parse("magnet:?dn=name&tr=udp%3A%2F%2Fexample")
    end

    test "rejects unsupported exact topics" do
      assert {:error, %MagnetError{message: "Unsupported exact topic" <> _}} =
               Magnet.parse("magnet:?xt=urn:ed2k:31d6cfe0d16ae931b73c59d7e0c089c0")

      assert {:error, %MagnetError{message: "Unsupported exact topic" <> _}} =
               Magnet.parse("magnet:?xt=oops")
    end

    test "rejects malformed info-hashes" do
      for xt <- [
            # bad length
            "urn:btih:abcdef",
            # 40 chars, not hex
            "urn:btih:" <> String.duplicate("zz", 20),
            # 32 chars, not base32 (0 and 1 are not in the alphabet)
            "urn:btih:" <> String.duplicate("01", 16),
            # v2: valid hex, wrong multihash prefix
            "urn:btmh:1120" <> @v2_hex,
            # v2: truncated digest
            "urn:btmh:1220" <> binary_part(@v2_hex, 0, 62),
            # v2: not hex
            "urn:btmh:zz20" <> @v2_hex
          ] do
        assert {:error, %MagnetError{}} = Magnet.parse("magnet:?xt=" <> xt)
      end
    end

    # 32 characters of padded base32 are only 19, 18, 17 or 16 bytes, and "1"
    # is not in the alphabet.
    test "rejects base32 info-hashes with padding or other characters" do
      for ending <- ["=", "===", "====", "======", "1"],
          base32 <- [@base32, String.downcase(@base32)],
          v2 <- ["", "&xt=urn:btmh:1220" <> @v2_hex] do
        hash = binary_part(base32, 0, 32 - byte_size(ending)) <> ending
        message = "Invalid v1 info-hash, bad base32: #{inspect(hash)}"

        assert Magnet.parse("magnet:?xt=urn:btih:" <> hash <> v2) ==
                 {:error, %MagnetError{message: message}}
      end
    end

    test "rejects repeated single-valued parameters" do
      base = "magnet:?xt=urn:btih:#{@hex}"

      for uri <- [
            base <> "&xt=urn:btih:#{String.upcase(@hex)}",
            base <> "&xt=urn:btmh:1220#{@v2_hex}&xt=urn:btmh:1220#{@v2_hex}",
            base <> "&dn=a&dn=b",
            base <> "&xl=1&xl=2",
            base <> "&so=1&so=2"
          ] do
        assert {:error, %MagnetError{message: "Duplicate parameter:" <> _}} = Magnet.parse(uri)
      end
    end

    test "rejects malformed percent-encoding" do
      for dn <- ["%zz", "%a", "100%", "%%41"] do
        assert {:error, %MagnetError{message: "Malformed percent-encoding" <> _}} =
                 Magnet.parse("magnet:?xt=urn:btih:#{@hex}&dn=#{dn}")
      end
    end

    test "rejects malformed lengths" do
      # "42%0A" decodes to "42\n": a `$`-anchored digit check would pass it.
      for xl <- ["-1", "1.5", "abc", "1e3", "+1", "42%0A", String.duplicate("9", 21)] do
        assert {:error, %MagnetError{message: "Invalid exact length" <> _}} =
                 Magnet.parse("magnet:?xt=urn:btih:#{@hex}&xl=#{xl}")
      end
    end

    test "rejects malformed select-only values" do
      for so <- ["x", "1,", ",1", "1,,2", "3-1", "1-", "-1", "1-2-3", "1%0A"] do
        assert {:error, %MagnetError{message: "Invalid select-only" <> _}} =
                 Magnet.parse("magnet:?xt=urn:btih:#{@hex}&so=#{so}")
      end
    end

    test "rejects malformed peer addresses" do
      # Unbracketed IPv6 ("2001:db8::1:6881") is ambiguous with the port,
      # so BEP-9 requires the [ipv6]:port form.
      for peer <- [
            "nohost",
            "host:",
            ":6881",
            "host:0",
            "host:65536",
            "host:abc",
            "h:1%0A",
            "2001:db8::1:6881",
            "%5B%5D:6881",
            "%5B::1:6881",
            "a%5Db:6881",
            "bad+host:6881",
            "%00:6881",
            "-host:6881",
            "host-:6881",
            "host..name:6881",
            "#{String.duplicate("a", 64)}:6881",
            "%5Bzz::1%5D:6881",
            "%5B1.2.3.4%5D:6881",
            "%5B1:2:3%5D:6881",
            # Neither IPv4 literals nor hostnames
            "256.0.0.1:6881",
            "192.0.2:6881",
            "192.0.2.7.1:6881",
            "192.0.2.07:6881",
            "3221225991:6881",
            "0x7f.0.0.1:6881",
            "127.0x.1:6881",
            "192.0.2.0X7:6881",
            "0xC0000207:6881"
          ] do
        assert {:error, %MagnetError{message: "Invalid peer address" <> _}} =
                 Magnet.parse("magnet:?xt=urn:btih:#{@hex}&x.pe=#{peer}")
      end
    end

    test "accepts hostname, IPv4, and bracketed IPv6 peer addresses" do
      peers = [
        "tracker-1.example.com:6881",
        "192.0.2.7.example.com:6881",
        "0x7f.0x.example.com:6881",
        "0x7g:6881",
        "192.0.2.7:6881",
        "255.255.255.255:6881",
        "[2001:db8::1]:6881",
        "[::ffff:192.0.2.7]:6881"
      ]

      query = Enum.map_join(peers, &("&x.pe=" <> URI.encode_www_form(&1)))
      assert Magnet.parse!("magnet:?xt=urn:btih:#{@hex}" <> query).peers == peers
    end

    test "limits peer hostnames to 253 bytes" do
      # The last label is within its own limit of 63 either way.
      [longest, too_long] =
        for last <- [61, 62],
            do: Enum.map_join([63, 63, 63, last], ".", &String.duplicate("a", &1))

      uri = "magnet:?xt=urn:btih:#{@hex}&x.pe="

      for port <- [":1", ":65535"] do
        assert Magnet.parse!(uri <> longest <> port).peers == [longest <> port]

        assert {:error, %MagnetError{message: "Invalid peer address" <> _}} =
                 Magnet.parse(uri <> too_long <> port)
      end
    end

    test "error messages stay bounded on oversized values" do
      huge = String.duplicate("a", 100_000)
      assert {:error, error} = Magnet.parse("magnet:?xt=urn:btih:#{huge}")
      assert byte_size(error.message) < 200
    end

    test "limits parameters, keywords, and select-only items to 10,000" do
      # The xt parameter counts as well, and so do empty and unknown ones.
      for {params, max, name} <- [
            {&String.duplicate("&tr=a", &1), 9_999, "parameters"},
            {&String.duplicate("&x=a", &1), 9_999, "parameters"},
            {&String.duplicate("&", &1), 9_999, "parameters"},
            {&("&kt=" <> String.duplicate("a+", &1)), 10_000, "keywords"},
            {&String.duplicate("&kt=a+b", div(&1, 2) + rem(&1, 2)), 10_000, "keywords"},
            {&("&so=" <> Enum.map_join(1..&1, ",", fn i -> i end)), 10_000,
             "select-only (so) items"}
          ] do
        uri = "magnet:?xt=urn:btih:#{@hex}"
        assert {:ok, %Magnet{}} = Magnet.parse(uri <> params.(max))

        assert Magnet.parse(uri <> params.(max + 1)) ==
                 {:error, %MagnetError{message: "Too many #{name}, the limit is 10000"}}
      end
    end

    test "takes little memory for adversarial input" do
      separators = ~w(& = + : , - . ? # [ ])
      units = ["&tr=a", "&kt=a"] ++ separators ++ Enum.map(separators, &("0" <> &1))

      for {before, rest} <- [
            {"&", ""},
            {"&", "=a"},
            {"&xt=urn:btmh:", ""},
            {"&dn=", ""},
            {"&xl=", ""},
            {"&kt=", ""},
            {"&so=0", ""},
            {"&x.pe=", ""},
            {"&x.pe=[", "]:1"}
          ],
          unit <- units do
        uri = "magnet:?xt=urn:btih:#{@hex}" <> before <> String.duplicate(unit, 100_000) <> rest

        {pid, ref} =
          spawn_monitor(fn ->
            # In words, so 4 MB. A list of all parts does not fit in there.
            Process.flag(:max_heap_size, %{size: 500_000, kill: true, error_logger: false})
            Magnet.parse(uri)
          end)

        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 10_000
        assert {before, unit, reason} == {before, unit, :normal}
      end
    end

    test "parse!/1 raises on malformed input" do
      assert_raise MagnetError, fn -> Magnet.parse!("magnet:?dn=x") end
    end
  end

  describe "to_string/1" do
    test "round-trips a fully populated struct" do
      magnet = %Magnet{
        info_hash: @raw,
        info_hash_v2: @v2_raw,
        display_name: "Example & File",
        length: 42,
        trackers: ["udp://tracker.example.com:80"],
        web_seeds: ["http://mirror.example/file"],
        acceptable_sources: ["http://source.example/file"],
        exact_sources: ["http://cache.example/file.torrent"],
        keywords: ["red", "hat"],
        select_only: [0, 2, 4..6],
        peers: ["192.0.2.7:6881", "[2001:db8::1]:6881"]
      }

      assert magnet |> Magnet.to_string() |> Magnet.parse!() == magnet
    end

    test "emits parameters in conventional order" do
      magnet = %Magnet{info_hash: @raw, display_name: "x", length: 1, trackers: ["t"]}
      assert Magnet.to_string(magnet) == "magnet:?xt=urn:btih:#{@hex}&dn=x&xl=1&tr=t"
    end

    test "emits both topics for hybrid torrents" do
      assert Magnet.to_string(%Magnet{info_hash: @raw, info_hash_v2: @v2_raw}) ==
               "magnet:?xt=urn:btih:#{@hex}&xt=urn:btmh:1220#{@v2_hex}"
    end

    test "leaves colons and brackets raw in peer addresses" do
      magnet = %Magnet{info_hash: @raw, peers: ["[2001:db8::1]:6881"]}
      assert Magnet.to_string(magnet) =~ "&x.pe=[2001:db8::1]:6881"
    end

    test "skips nil and empty values" do
      magnet = %Magnet{info_hash: @raw, display_name: "", trackers: ["", "t"]}
      assert Magnet.to_string(magnet) == "magnet:?xt=urn:btih:#{@hex}&tr=t"
    end

    test "implements String.Chars" do
      assert "#{%Magnet{info_hash: @raw}}" == "magnet:?xt=urn:btih:#{@hex}"
    end

    test "raises without an info-hash" do
      assert_raise MagnetError, "Cannot render a magnet URI without an info-hash", fn ->
        Magnet.to_string(%Magnet{display_name: "x"})
      end
    end

    test "raises on invalid field values" do
      for magnet <- [
            %Magnet{info_hash: "too short"},
            %Magnet{info_hash: @raw <> "x"},
            %Magnet{info_hash_v2: @raw},
            %Magnet{info_hash: @raw, length: -1},
            %Magnet{info_hash: @raw, display_name: 42},
            %Magnet{info_hash: @raw, trackers: [:not_a_string]},
            %Magnet{info_hash: @raw, trackers: "not a list"},
            %Magnet{info_hash: @raw, keywords: ["two words"]},
            %Magnet{info_hash: @raw, select_only: [-1]},
            %Magnet{info_hash: @raw, select_only: [3..1//-1]},
            %Magnet{info_hash: @raw, select_only: [0..6//2]},
            %Magnet{info_hash: @raw, select_only: [Integer.pow(10, 20)]},
            %Magnet{info_hash: @raw, select_only: [1..Integer.pow(10, 20)]},
            %Magnet{info_hash: @raw, length: Integer.pow(10, 20)},
            %Magnet{info_hash: @raw, peers: ["256.0.0.1:6881"]},
            %Magnet{info_hash: @raw, peers: ["nohost"]},
            %Magnet{info_hash: @raw, peers: ["host:99999"]},
            %Magnet{info_hash: @raw, peers: ["2001:db8::1:6881"]}
          ] do
        assert_raise MagnetError, fn -> Magnet.to_string(magnet) end
      end
    end

    # Where parse/1 splits kt: all Unicode whitespace but no-break spaces.
    @separators [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0x1680] ++
                  Enum.to_list(0x2000..0x2006) ++
                  [0x2008, 0x2009, 0x200A, 0x2028, 0x2029, 0x205F, 0x3000]

    test "raises on keywords that parse/1 would split" do
      for char <- @separators,
          space = <<char::utf8>>,
          keyword <- [space, space <> "b", "a" <> space, "a" <> space <> "b", <<0xFF>> <> space] do
        uri = "magnet:?xt=urn:btih:#{@hex}&kt=#{URI.encode_www_form(keyword)}"
        assert Magnet.parse!(uri).keywords != [keyword]

        for keywords <- [[keyword], ["a", keyword]] do
          assert_raise MagnetError, ~r/^keywords must not contain whitespace/, fn ->
            Magnet.to_string(%Magnet{info_hash: @raw, keywords: keywords})
          end
        end
      end
    end

    test "renders keywords that parse/1 keeps whole" do
      # Every other character up to U+30FF, and bytes that are not UTF-8,
      # including the parts of a U+3000.
      characters = for char <- Enum.to_list(0..0x30FF) -- @separators, do: <<char::utf8>>
      keywords = characters ++ ["\uFEFF", "&b=c#d", <<0xFF>>, <<0xE3, 0x80>>, <<0x80>>]

      for keywords <- Enum.chunk_every(keywords, 10_000) do
        magnet = %Magnet{info_hash: @raw, keywords: keywords}
        assert magnet |> Magnet.to_string() |> Magnet.parse!() == magnet
      end
    end

    test "raises on more items than parse/1 accepts" do
      for {field, item, max, name} <- [
            {:trackers, "a", 9_999, "parameters"},
            {:peers, "a:1", 9_999, "parameters"},
            {:keywords, "a", 10_000, "keywords"},
            {:select_only, 1, 10_000, "select-only (so) items"}
          ] do
        magnet = &struct(%Magnet{info_hash: @raw}, [{field, List.duplicate(item, &1)}])
        assert max |> magnet.() |> Magnet.to_string() |> Magnet.parse!() == magnet.(max)

        assert_raise MagnetError, "Too many #{name}, the limit is 10000", fn ->
          Magnet.to_string(magnet.(max + 1))
        end
      end
    end

    test "counts the items of a list before it renders them" do
      for {field, item} <- [
            trackers: "a",
            web_seeds: "a",
            acceptable_sources: "a",
            exact_sources: "a",
            keywords: "a",
            select_only: 1,
            peers: "a:1"
          ] do
        items = List.duplicate(item, 10_000) ++ [:invalid]

        assert_raise MagnetError, ~r/^Too many .*, the limit is 10000$/, fn ->
          Magnet.to_string(struct(%Magnet{info_hash: @raw}, [{field, items}]))
        end
      end
    end

    test "does not count empty strings, which it leaves out" do
      empty = List.duplicate("", 10_001)
      magnet = %Magnet{info_hash: @raw, trackers: empty ++ ["t"], peers: empty ++ ["a:1"]}
      assert Magnet.to_string(magnet) == "magnet:?xt=urn:btih:#{@hex}&tr=t&x.pe=a:1"
    end

    test "renders values up to the parser's 20-digit integer limit" do
      magnet = %Magnet{
        info_hash: @raw,
        length: Integer.pow(10, 20) - 1,
        select_only: [Integer.pow(10, 20) - 1]
      }

      assert magnet |> Magnet.to_string() |> Magnet.parse!() == magnet
    end

    test "raises on improper lists" do
      for field <- [
            :trackers,
            :web_seeds,
            :acceptable_sources,
            :exact_sources,
            :keywords,
            :select_only,
            :peers
          ] do
        magnet = struct(%Magnet{info_hash: @raw}, [{field, Enum.to_list(0..99) ++ 100}])
        message = "#{field} must be a proper list, got the tail: 100"

        assert_raise MagnetError, message, fn -> Magnet.to_string(magnet) end
      end
    end

    @tag timeout: 10_000
    test "errors describe lists that only start like a charlist" do
      # `inspect/2` raises for the first one, and never returns for the second.
      for length <- [32, 4096], list = List.duplicate(?a, length) ++ [0.5] do
        for fields <- [[display_name: list], [trackers: [list]], [peers: ["a:1" | {list}]]] do
          assert_raise MagnetError, ~r/got.*\[97, 97, 97, /, fn ->
            Magnet.to_string(struct(%Magnet{info_hash: @raw}, fields))
          end
        end
      end

      assert_raise MagnetError, ~S(dn must be a string, got: ~c"name"), fn ->
        Magnet.to_string(%Magnet{info_hash: @raw, display_name: ~c"name"})
      end
    end

    test "keeps error messages bounded for huge integers" do
      magnet = %Magnet{info_hash: @raw, length: Integer.pow(10, 500)}
      error = assert_raise MagnetError, fn -> Magnet.to_string(magnet) end
      assert byte_size(error.message) < 200
    end
  end

  describe "from_torrent/1" do
    @single_file File.read!(Path.expand("./test/_data/ubuntu-14.04.4-desktop-amd64.iso.torrent"))
    @multi_file File.read!(Path.expand("./test/_data/huck_finn_librivox_archive.torrent"))

    test "builds a magnet link from a single-file torrent" do
      assert {:ok, magnet} = Magnet.from_torrent(@single_file)

      # Independently computed: the SHA-1 of the raw info dictionary bytes,
      # sliced straight out of the file (see "matches a raw byte slice").
      assert Base.encode16(magnet.info_hash, case: :lower) ==
               "33395da120c9a4758e896ded4dec5f2495c9973f"

      assert magnet.info_hash_v2 == nil
      assert magnet.display_name == "ubuntu-14.04.4-desktop-amd64.iso"
      assert magnet.length == 1_069_547_520

      assert magnet.trackers == [
               "http://torrent.ubuntu.com:6969/announce",
               "http://ipv6.torrent.ubuntu.com:6969/announce"
             ]
    end

    test "builds a magnet link from a multi-file torrent" do
      assert {:ok, magnet} = Magnet.from_torrent(@multi_file)

      assert Base.encode16(magnet.info_hash, case: :lower) ==
               "a40d3a5b3e9f32a1f5540875e2188f6b7709fc58"

      assert magnet.display_name == "huck_finn_librivox"

      # The sum of all 321 file lengths.
      torrent = Bento.torrent!(@multi_file)
      assert magnet.length == torrent.info.files |> Enum.map(& &1.length) |> Enum.sum()

      # BEP-19 url-list entries become web seeds.
      assert "https://archive.org/download/" in magnet.web_seeds
    end

    test "info-hash matches a raw byte slice of the torrent file" do
      for bytes <- [@single_file, @multi_file] do
        # An independent oracle: the info value's bytes are located by
        # parsing one value off the input right after the "info" key.
        {pos, 6} = :binary.match(bytes, "4:info")
        start = pos + 6
        value_and_rest = binary_part(bytes, start, byte_size(bytes) - start)
        {_value, rest} = Bento.decode_prefix!(value_and_rest)
        info_bytes = binary_part(value_and_rest, 0, byte_size(value_and_rest) - byte_size(rest))

        assert Magnet.from_torrent!(bytes).info_hash == :crypto.hash(:sha, info_bytes)
      end
    end

    test "hashes the original bytes of non-canonical files" do
      # Unsorted info keys: hashing a re-sorted re-encoding would produce a
      # different (wrong) hash than clients hashing the file as-is.
      info = "d6:pieces20:#{<<0::160>>}4:name7:example6:lengthi42e12:piece lengthi16384ee"
      torrent = "d8:announce7:udp://t4:info#{info}e"

      assert Magnet.from_torrent!(torrent).info_hash == :crypto.hash(:sha, info)
    end

    test "prefers the nonstandard name.utf-8 key for the display name" do
      data =
        Bento.encode!(%{
          "info" => %{
            "length" => 1,
            "name" => <<"caf", 0xE9>>,
            "name.utf-8" => "café",
            "pieces" => <<0::160>>
          }
        })

      assert Magnet.from_torrent!(data).display_name == "café"
    end

    test "uses announce when announce-list is absent or empty" do
      base = %{"info" => %{"length" => 1, "name" => "x", "pieces" => <<0::160>>}}

      data = Bento.encode!(Map.put(base, "announce", "udp://a"))
      assert Magnet.from_torrent!(data).trackers == ["udp://a"]

      data = Bento.encode!(base |> Map.put("announce", "udp://a") |> Map.put("announce-list", []))
      assert Magnet.from_torrent!(data).trackers == ["udp://a"]

      assert Magnet.from_torrent!(Bento.encode!(base)).trackers == []
    end

    test "flattens and deduplicates announce-list tiers" do
      data =
        Bento.encode!(%{
          "announce" => "udp://a",
          "announce-list" => [["udp://a", "udp://b"], ["udp://a"], ["udp://c"]],
          "info" => %{"length" => 1, "name" => "x", "pieces" => <<0::160>>}
        })

      assert Magnet.from_torrent!(data).trackers == ["udp://a", "udp://b", "udp://c"]
    end

    test "excludes BEP-47 padding files from the length" do
      data =
        Bento.encode!(%{
          "info" => %{
            "files" => [
              %{"length" => 100, "path" => ["a.txt"]},
              %{"attr" => "p", "length" => 28, "path" => [".pad", "28"]},
              # Other attr flags (executable) still count.
              %{"attr" => "x", "length" => 50, "path" => ["b"]}
            ],
            "name" => "x",
            "piece length" => 128,
            "pieces" => <<0::320>>
          }
        })

      assert Magnet.from_torrent!(data).length == 150
    end

    test "excludes BEP-47 symlinks from the length, whether they have one or not" do
      for attributes <- [
            %{"attr" => "l"},
            # The flags come in any order.
            %{"attr" => "xl"},
            %{"attr" => "lx"},
            %{"attr" => "l", "length" => 100}
          ] do
        symlink = Map.put(attributes, "symlink path", ["a"])
        files = [%{"length" => 100, "path" => ["a"]}, Map.put(symlink, "path", ["b"])]

        tree = %{
          "a" => %{"" => %{"length" => 100, "pieces root" => <<0::256>>}},
          "b" => %{"" => symlink}
        }

        for info <- [
              %{"files" => files, "pieces" => <<0::160>>},
              %{"file tree" => tree, "meta version" => 2}
            ] do
          assert Magnet.from_torrent!(Bento.encode!(%{"info" => info})).length == 100
        end
      end
    end

    test "builds a hybrid magnet link from a BEP-52 hybrid torrent" do
      data =
        Bento.encode!(%{
          "info" => %{
            "file tree" => %{"x" => %{"" => %{"length" => 42, "pieces root" => <<0::256>>}}},
            "length" => 42,
            "meta version" => 2,
            "name" => "x",
            "piece length" => 16_384,
            "pieces" => <<0::160>>
          }
        })

      magnet = Magnet.from_torrent!(data)
      assert byte_size(magnet.info_hash) == 20
      assert byte_size(magnet.info_hash_v2) == 32
      assert magnet.length == 42
    end

    test "builds a v2-only magnet link with the file tree's total length" do
      info = %{
        "file tree" => %{
          "dir" => %{
            "a.txt" => %{"" => %{"length" => 10, "pieces root" => <<0::256>>}},
            "b.txt" => %{"" => %{"length" => 20, "pieces root" => <<1::256>>}}
          },
          "c.txt" => %{"" => %{"length" => 30, "pieces root" => <<2::256>>}},
          "empty" => %{},
          # A directory with a single entry is not a file.
          "one" => %{
            "sub" => %{"d.txt" => %{"" => %{"length" => 40, "pieces root" => <<3::256>>}}}
          }
        },
        "meta version" => 2,
        "name" => "x",
        "piece length" => 16_384
      }

      data = Bento.encode!(%{"info" => info})
      magnet = Magnet.from_torrent!(data)

      assert magnet.info_hash == nil
      assert magnet.info_hash_v2 == :crypto.hash(:sha256, Bento.encode!(info))
      assert magnet.length == 100
    end

    test "gives no length for file trees that BEP-52 forbids" do
      file = %{"" => %{"length" => 42, "pieces root" => <<0::256>>}}

      for tree <- [
            # The root is a file.
            file,
            # A file has siblings.
            %{"x" => Map.put(file, "y", file)},
            # A file or a directory has an empty name.
            %{"" => file},
            %{"" => %{"y" => file}},
            %{"x" => %{"" => file, "y" => file}},
            # The attributes of a file are not a dictionary.
            %{"x" => %{"" => 42}}
          ] do
        info = %{"file tree" => tree, "meta version" => 2}
        assert Magnet.from_torrent!(Bento.encode!(%{"info" => info})).length == nil
      end
    end

    test "returned strings do not retain the torrent binary" do
      # Strings of 64+ bytes (such as passkey tracker URLs) decode as
      # sub-binaries into the input; shorter ones land on the heap anyway.
      url = "http://tracker.example.com/announce?passkey=" <> String.duplicate("a", 64)

      data =
        Bento.encode!(%{
          "announce" => url,
          "url-list" => [url <> "/webseed"],
          "info" => %{
            "length" => 1,
            "name" => String.duplicate("n", 80),
            "pieces" => :binary.copy(<<0::160>>, 100)
          }
        })

      magnet = Magnet.from_torrent!(data)
      strings = [magnet.display_name | magnet.trackers ++ magnet.web_seeds]
      assert length(strings) == 3

      for string <- strings do
        # A sub-binary into the torrent would reference all of its bytes.
        assert :binary.referenced_byte_size(string) == byte_size(string)
      end
    end

    test "drops trackers and web seeds past the first 4,000, keeping the struct renderable" do
      urls = for i <- 1..10_000, do: "http://example.com/#{i}"

      data =
        Bento.encode!(%{
          "announce-list" => [urls],
          "url-list" => urls,
          "info" => %{"length" => 1, "name" => "a", "pieces" => "", "meta version" => 2}
        })

      magnet = Magnet.from_torrent!(data)
      assert magnet.trackers == Enum.take(urls, 4_000)
      assert magnet.web_seeds == Enum.take(urls, 4_000)
      assert magnet |> Magnet.to_string() |> Magnet.parse!() == magnet
    end

    test "drops lengths past the rendering bound, keeping the struct renderable" do
      data =
        Bento.encode!(%{
          "info" => %{
            "length" => Integer.pow(10, 21),
            "name" => "x",
            "pieces" => <<0::160>>
          }
        })

      magnet = Magnet.from_torrent!(data)
      assert magnet.length == nil
      assert magnet |> Magnet.to_string() |> Magnet.parse!() == magnet
    end

    test "rejects data that is not a metainfo dictionary" do
      assert {:error, %Bento.SyntaxError{}} = Magnet.from_torrent("not bencoding")
      assert {:error, %MagnetError{message: msg}} = Magnet.from_torrent("i42e")
      assert msg == "Invalid metainfo file: not a dictionary"

      assert {:error, %MagnetError{}} = Magnet.from_torrent("de")
      assert {:error, %MagnetError{}} = Magnet.from_torrent("d4:infoi42ee")

      # An info dictionary that is neither v1 nor v2.
      assert {:error, %MagnetError{}} =
               Magnet.from_torrent(Bento.encode!(%{"info" => %{"name" => "x"}}))
    end

    test "rejects torrents of a newer meta version" do
      v1 = %{"length" => 1, "name" => "x", "pieces" => <<0::160>>}

      for info <- [%{"meta version" => 3}, Map.put(v1, "meta version", 3)] do
        data = Bento.encode!(%{"info" => info})
        assert {:error, %MagnetError{message: msg}} = Magnet.from_torrent(data)
        assert msg == "Unsupported metainfo file: meta version 3"
      end
    end

    test "rejects duplicate info dictionaries" do
      info = "d6:lengthi1e4:name1:x6:pieces20:#{<<0::160>>}e"
      data = "d4:info#{info}4:info#{info}e"

      assert {:error, %MagnetError{message: msg}} = Magnet.from_torrent(data)
      assert msg == "Invalid metainfo file: duplicate info dictionary"
    end

    test "from_torrent!/1 raises on error" do
      assert_raise MagnetError, fn -> Magnet.from_torrent!("de") end
      assert_raise Bento.SyntaxError, fn -> Magnet.from_torrent!("oops") end
    end
  end
end
