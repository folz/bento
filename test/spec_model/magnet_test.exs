defmodule Bento.SpecModel.MagnetTest do
  @moduledoc """
  Checks `Bento.Magnet` against BEP-9, BEP-52 and BEP-53, sweeping the
  grammar of each parameter in turn. See `bencoding_test.exs` for the
  `:spec_deviation` tag.
  """

  use ExUnit.Case, async: true

  alias Bento.Magnet

  @btih "xt=urn:btih:" <> String.duplicate("ab", 20)
  @btmh "xt=urn:btmh:1220" <> String.duplicate("cd", 32)

  # Bento's own limit of 20 digits.
  @max_integer Integer.pow(10, 20) - 1

  # BEP-9: "hostname:port, ipv4-literal:port or [ipv6-literal]:port".
  defmodule Peer do
    def valid?(address) do
      case Regex.run(~r/\A(.*):([0-9]{1,5})\z/s, address) do
        [_, host, port] -> String.to_integer(port) in 1..65_535 and host?(host)
        nil -> false
      end
    end

    # RFC 1123, 2.1: a dotted-decimal host is an address, never a name.
    def numeric?(address), do: address =~ ~r/\A[0-9.]+:/

    defp host?("[" <> rest), do: String.ends_with?(rest, "]") and ipv6?(String.trim(rest, "]"))
    defp host?(host), do: if(host =~ ~r/\A[0-9.]+\z/, do: ipv4?(host), else: name?(host))

    defp ipv4?(host) do
      octets = String.split(host, ".")

      length(octets) == 4 and
        Enum.all?(octets, &(&1 =~ ~r/\A(0|[1-9][0-9]{0,2})\z/ and String.to_integer(&1) <= 255))
    end

    defp name?(host) do
      byte_size(host) <= 253 and
        host
        |> String.split(".")
        |> Enum.all?(&(byte_size(&1) <= 63 and &1 =~ ~r/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?\z/i))
    end

    # RFC 4291, 2.2: eight groups, or fewer around a single "::".
    defp ipv6?(host) do
      case String.split(host, "::") do
        [all] ->
          groups(all) == 8

        ["", ""] ->
          true

        ["", right] ->
          groups(right) in 1..7

        [left, ""] ->
          not (left =~ ".") and groups(left) in 1..7

        [left, right] ->
          not (left =~ ".") and groups(left) >= 1 and groups(right) >= 1 and
            groups(left) + groups(right) <= 7

        _ ->
          false
      end
    end

    # The number of 16-bit groups; an IPv4 address may stand for the last
    # two. Far below zero, so that no sum is valid, if one is malformed.
    defp groups(string) do
      {first, [last]} = string |> String.split(":") |> Enum.split(-1)

      cond do
        not Enum.all?(first, &group?/1) -> -99
        group?(last) -> length(first) + 1
        ipv4?(last) -> length(first) + 2
        true -> -99
      end
    end

    defp group?(string), do: string =~ ~r/\A[0-9a-f]{1,4}\z/i
  end

  describe "magnet links" do
    test "need a topic and repeat nothing that has a single value" do
      parameters = [
        btih: @btih,
        btmh: @btmh,
        dn: "dn=a",
        xl: "xl=1",
        so: "so=1",
        many: "tr=u",
        many: "tr.1=v",
        many: "kt=a+b",
        many: "x.pe=h:1",
        ignored: "dn=",
        ignored: "x=y",
        ignored: "x",
        ignored: ""
      ]

      for a <- parameters, b <- parameters, c <- parameters do
        {kinds, strings} = Enum.unzip([a, b, c])
        single = Enum.filter(kinds, &(&1 in [:btih, :btmh, :dn, :xl, :so]))
        valid? = (:btih in kinds or :btmh in kinds) and single == Enum.uniq(single)
        assert match?({:ok, _}, check("magnet:?" <> Enum.join(strings, "&"))) == valid?
      end
    end

    test "put every parameter in its field, in order" do
      uri =
        "magnet:?#{@btih}&#{@btmh}&dn=a&xl=1&tr=b&tr=c&tr.1=d&ws=e&ws=f&as=g&as=h" <>
          "&xs=i&xs=j&kt=k+l&kt=m&so=2,4-6&x.pe=n:1&x.pe=[::1]:2"

      assert check(uri) ==
               {:ok,
                %Magnet{
                  info_hash: :binary.copy(<<0xAB>>, 20),
                  info_hash_v2: :binary.copy(<<0xCD>>, 32),
                  display_name: "a",
                  length: 1,
                  trackers: ["b", "c", "d"],
                  web_seeds: ["e", "f"],
                  acceptable_sources: ["g", "h"],
                  exact_sources: ["i", "j"],
                  keywords: ["k", "l", "m"],
                  select_only: [2, 4..6],
                  peers: ["n:1", "[::1]:2"]
                }}
    end

    test "take info-hashes of the right length and alphabet" do
      for length <- 0..80 do
        hash = String.duplicate("a", length)
        assert match?({:ok, _}, check("magnet:?xt=urn:btih:" <> hash)) == length in [32, 40]
      end

      # `=` is left to D1.
      for {length, alphabet} <- [{40, ~r/\A[0-9a-f]\z/i}, {32, ~r/\A[a-z2-7]\z/i}],
          offset <- [0, 15, length - 1],
          byte <- Enum.to_list(0..255) -- [?=] do
        hash = put_byte(String.duplicate("a", length), offset, byte)
        valid? = <<byte>> =~ alphabet
        assert match?({:ok, _}, check("magnet:?xt=urn:btih:" <> escape(hash))) == valid?
      end

      # BEP-52 only defines the sha2-256 multihash: code 0x12, 32 bytes.
      for code <- 0..255, length <- [0, 20, 31, 32, 33, 64] do
        hash = Base.encode16(<<code, length>>) <> String.duplicate("ab", length)
        valid? = {code, length} == {0x12, 32}
        assert match?({:ok, _}, check("magnet:?xt=urn:btmh:" <> hash)) == valid?
      end
    end

    test "decode info-hashes, whatever their encoding and case" do
      for byte <- 0..255, v1 = :binary.copy(<<byte>>, 20), v2 = :binary.copy(<<byte>>, 32) do
        for hash <- [Base.encode16(v1), Base.encode32(v1)],
            hash <- [hash, String.downcase(hash)] do
          assert {:ok, %{info_hash: ^v1}} = check("magnet:?xt=urn:btih:" <> hash)
        end

        for hash <- [Base.encode16(v2), Base.encode16(v2, case: :lower)] do
          assert {:ok, %{info_hash_v2: ^v2}} = check("magnet:?xt=urn:btmh:1220" <> hash)
        end
      end
    end

    test "decode every percent-escape, and only those" do
      for a <- 0..255, b <- 0..255, a not in ~c"&#", b not in ~c"&#" do
        expected =
          case Base.decode16(<<a, b>>, case: :mixed) do
            {:ok, byte} -> byte
            :error -> nil
          end

        case parse("dn=" <> <<?%, a, b>>) do
          {:ok, magnet} -> assert magnet.display_name == expected
          {:error, _} -> assert expected == nil
        end
      end
    end

    test "take any other byte as it is" do
      for byte <- 0..255, byte not in ~c"%&#" do
        name = if byte == ?+, do: "a b", else: <<?a, byte, ?b>>
        assert {:ok, %{display_name: ^name}} = parse("dn=" <> <<?a, byte, ?b>>)
      end

      # "&" ends a parameter, and "#" the whole query.
      assert {:ok, %{display_name: "a", length: 1}} = parse("dn=a&b&xl=1")
      assert {:ok, %{display_name: "a", length: nil}} = parse("dn=a#b&xl=1")
    end

    test "may number their parameters" do
      for suffix <- strings(~c".01a\n", 4) do
        numbered? = suffix == "" or suffix =~ ~r/\A\.[0-9]+\z/
        assert {:ok, magnet} = parse("tr" <> escape(suffix) <> "=u")
        assert magnet.trackers == if(numbered?, do: ["u"], else: [])
      end
    end

    # BEP-53: indices and inclusive ranges, separated by commas.
    test "select files by the BEP-53 grammar" do
      for value <- strings(~c"019,- x", 5), value != "" do
        items = value |> String.split(",") |> Enum.map(&select_item/1)
        expected = if nil in items, do: nil, else: items

        case parse("so=" <> value) do
          {:ok, magnet} -> assert magnet.select_only == expected
          {:error, _} -> assert expected == nil
        end
      end
    end

    test "take exactly the peer addresses BEP-9 allows" do
      {valid, invalid} = Enum.split_with(addresses(), &Peer.valid?/1)
      assert length(valid) == 518
      for address <- valid, do: assert(peer_accepted?(address))

      # Impossible numeric hosts are left to D9.
      for address <- invalid, not Peer.numeric?(address), do: refute(peer_accepted?(address))
    end

    # "raising `Bento.MagnetError` if the struct holds no info-hash or
    # otherwise invalid values"
    test "are rendered from valid fields only" do
      texts = ["", "a", "a b", "h:1", "h:0", <<0xFF>>, <<0::160>>, <<0::256>>, <<1::1>>]
      numbers = [-1, 0, 1.5, @max_integer, @max_integer + 1]
      ranges = [1..2, 2..2, 2..1//1, 2..1//-1, 1..3//2, -1..1, 0..@max_integer]
      items = [nil, :a, %{}, [], 0..(@max_integer + 1)] ++ texts ++ numbers ++ ranges
      hashes = %Magnet{info_hash: <<0::160>>, info_hash_v2: <<0::256>>}

      for field <- Map.keys(hashes) -- [:__struct__],
          value <- items ++ Enum.map(items, &[&1]) ++ Enum.map(items, &[&1, "a"]) do
        if valid?(field, value) do
          assert Magnet.parse(to_string(struct(hashes, [{field, value}]))) ==
                   {:ok, struct(hashes, [{field, without_blanks(value)}])}
        else
          assert_raise Bento.MagnetError, fn -> to_string(struct(hashes, [{field, value}])) end
        end
      end

      assert_raise Bento.MagnetError, fn -> to_string(%Magnet{}) end
    end

    test "carry any byte in any text field" do
      for byte <- 0..255, value = <<?a, byte, ?b>> do
        fields = [display_name: value, trackers: [value], web_seeds: [value]]
        magnet = struct(%Magnet{info_hash: <<0::160>>}, fields)
        assert magnet |> to_string() |> Magnet.parse() == {:ok, magnet}
      end
    end
  end

  describe "deviations" do
    # BEP-9: "the 32 character base32 encoded info-hash".
    @tag :spec_deviation
    test "D1: padded base32 does not pass for an info-hash" do
      for padding <- 1..32 do
        hash = String.duplicate("a", 32 - padding) <> String.duplicate("=", padding)
        assert {:error, _} = Magnet.parse("magnet:?xt=urn:btih:" <> hash)
      end
    end

    # "rendered URIs always parse back"
    @tag :spec_deviation
    test "D6: keywords survive rendering, or are refused" do
      for codepoint <- Enum.concat(0..0xD7FF, 0xE000..0x10FFFF),
          keyword = <<?a, codepoint::utf8, ?b>>,
          String.split(keyword) != [keyword] do
        magnet = %Magnet{info_hash: <<0::160>>, keywords: [keyword]}

        try do
          assert Magnet.parse!(to_string(magnet)).keywords == [keyword]
        rescue
          Bento.MagnetError -> :refused
        end
      end
    end

    @tag :spec_deviation
    test "D7: improper lists are refused like other invalid values" do
      for field <- [:trackers, :web_seeds, :keywords, :select_only, :peers] do
        magnet = struct(%Magnet{info_hash: <<0::160>>}, [{field, ["h:1" | "h:2"]}])
        assert_raise Bento.MagnetError, fn -> to_string(magnet) end
      end
    end

    @tag :spec_deviation
    test "D9: numeric hosts are IPv4 addresses" do
      for address <- addresses(), Peer.numeric?(address), not Peer.valid?(address) do
        refute peer_accepted?(address)
      end
    end
  end

  # The parameter at the end keeps the value under test away from the end of
  # the URI, where whitespace is trimmed.
  defp parse(parameter), do: check("magnet:?#{@btih}&" <> parameter <> "&x=y")

  # Whatever is accepted must also survive rendering.
  defp check(uri) do
    with {:ok, magnet} <- Magnet.parse(uri) do
      assert magnet |> to_string() |> Magnet.parse() == {:ok, magnet}
      {:ok, magnet}
    end
  end

  # The struct's documented types, and what a link can express.
  defp valid?(:info_hash, value), do: value == nil or match?(<<_::160>>, value)
  defp valid?(:info_hash_v2, value), do: value == nil or match?(<<_::256>>, value)
  defp valid?(:display_name, value), do: value == nil or is_binary(value)
  defp valid?(:length, value), do: value == nil or index?(value)

  defp valid?(field, list) do
    is_list(list) and
      Enum.all?(list, fn item ->
        case {field, item} do
          {:select_only, first..last//step} ->
            step == 1 and index?(first) and last in first..@max_integer//1

          {:select_only, index} ->
            index?(index)

          {:keywords, word} ->
            is_binary(word) and String.split(word) == [word]

          {:peers, address} ->
            address == "" or (is_binary(address) and Peer.valid?(address))

          {_, text} ->
            is_binary(text)
        end
      end)
  end

  defp index?(value), do: is_integer(value) and value in 0..@max_integer

  defp without_blanks(""), do: nil
  defp without_blanks(list) when is_list(list), do: List.delete(list, "")
  defp without_blanks(value), do: value

  defp peer_accepted?(address), do: match?({:ok, _}, parse("x.pe=" <> escape(address)))

  defp addresses do
    octets = ["", "0", "1", "00", "01", "99", "255", "256", "999", "1000"]
    group = &Enum.join(List.duplicate("1", &1), ":")

    Enum.concat([
      for(host <- strings(~c"a1.-_:", 4), do: host <> ":80"),
      for(host <- strings(~c"0f:.g", 5), do: "[" <> host <> "]:80"),
      for(port <- strings(~c"016-\n", 4), do: "h:" <> port),
      for(port <- [65_535, 65_536, 99_999], do: "h:#{port}"),
      for(size <- 62..64, do: String.duplicate("a", size) <> ":80"),
      for(size <- 252..254, do: binary_part(String.duplicate("a.a", 90), 0, size) <> ":80"),
      for(
        byte <- 0..255,
        host <- [<<byte, "a">>, <<"a", byte>>, <<"a", byte, "a">>],
        do: host <> ":80"
      ),
      for(
        octet <- octets,
        position <- 0..3,
        do: Enum.join(List.replace_at([1, 2, 3, 4], position, octet), ".") <> ":80"
      ),
      for(
        left <- 0..9,
        right <- 0..9,
        last <- ["", ":1.2.3.4", ":1.2.3.256"],
        gap <- ["::", ":"],
        do: "[" <> group.(left) <> gap <> group.(right) <> last <> "]:80"
      )
    ])
  end

  defp select_item(item) do
    case Regex.run(~r/\A([0-9]+)(?:-([0-9]+))?\z/, item) do
      [_, index] -> String.to_integer(index)
      [_, first, last] -> range(String.to_integer(first), String.to_integer(last))
      nil -> nil
    end
  end

  defp range(first, last) when first <= last, do: first..last
  defp range(_first, _last), do: nil

  defp strings(alphabet, max) do
    [""]
    |> Stream.iterate(&for(string <- &1, byte <- alphabet, do: <<string::binary, byte>>))
    |> Enum.take(max + 1)
    |> Enum.concat()
  end

  defp put_byte(string, offset, byte) do
    <<before::binary-size(^offset), _, rest::binary>> = string
    <<before::binary, byte, rest::binary>>
  end

  defp escape(string), do: for(<<byte <- string>>, into: "", do: "%" <> Base.encode16(<<byte>>))
end
