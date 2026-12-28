Code.require_file("bep3_helper.exs", __DIR__)

defmodule Bento.SpecModel.BencodingTest do
  @moduledoc """
  Checks the decoder and the encoder against the BEP-3 model in
  `bep3_helper.exs`. CONFORMANCE.md describes the method and the results.

  `BENTO_MODEL_DEPTH` sets the length up to which every string is tried
  (default 5). The last byte takes all 256 values, the ones before it those of
  `Bep3.representatives/0`. Each further byte takes about ten times longer.
  """

  use ExUnit.Case, async: true

  alias Bento.SpecModel.{Bep3, Grammar}
  alias Bento.{Fragment, OrderedDict}

  @depth String.to_integer(System.get_env("BENTO_MODEL_DEPTH", "5"))
  @modes [:strict, :lenient, :ordered]
  @representatives Bep3.representatives()

  defmodule Plain do
    defstruct a: 1, b: "x"
  end

  defmodule Derived do
    @derive Bento.Encoder
    defstruct z: 1, a: nil, mm: "m"
  end

  defmodule DerivedWithoutNil do
    @derive {Bento.Encoder, skip_nil: true}
    defstruct z: 1, a: nil, mm: "m"
  end

  describe "the model itself" do
    test "recognizes exactly the language its grammar generates" do
      content = ~c"01:ei" ++ [0xFF]
      grammar = Grammar.new(content, [0, 1, 2, 3, 9])
      generated = Enum.flat_map(0..8, &Grammar.values(grammar, &1))

      recognized =
        for {word, value} <- Bep3.words(Enum.uniq(content ++ ~c"01239ilde:-"), 8),
            only_bytes?(value, content),
            do: {word, value}

      assert length(generated) == 20_979
      assert Enum.sort(generated) == Enum.sort(recognized)
    end

    test "agrees with every example in BEP-3" do
      assert Bep3.run("4:spam") == {:accept, "spam"}
      assert Bep3.run("i3e") == {:accept, 3}
      assert Bep3.run("i-3e") == {:accept, -3}
      assert Bep3.run("i0e") == {:accept, 0}
      assert Bep3.run("i-0e") == {:reject, 2, :negative_zero}
      assert Bep3.run("i03e") == {:reject, 2, :integer_leading_zero}
      assert Bep3.run("l4:spam4:eggse") == {:accept, ["spam", "eggs"]}

      assert Bep3.run("d3:cow3:moo4:spam4:eggse") ==
               {:accept, {:dict, [{"cow", "moo"}, {"spam", "eggs"}]}}

      assert Bep3.run("d4:spaml1:a1:bee") == {:accept, {:dict, [{"spam", ["a", "b"]}]}}
    end

    # This is what makes the "in every state" tests below complete: a parser
    # in a state that allows other bytes than the right one answers some probe
    # differently. States that allow the same bytes differ in the values read
    # so far, and the tests compare those as well.
    test "has probes that tell its states apart" do
      states = for {_, config} <- Bep3.states(@representatives, :any), do: config

      confused =
        for config <- states,
            probes = Bep3.probes(config),
            other <- states,
            context(config) != context(other),
            Enum.all?(probes, &(answer(config, &1) == answer(other, &1))),
            do: {config, other}

      assert confused == []
    end
  end

  describe "decoder" do
    for mode <- @modes do
      # A prefix the model rejects is not extended: the parser must report
      # that same byte, so it cannot have looked any further.
      @tag timeout: :infinity
      test "agrees with the model on every string of up to #{@depth} bytes (#{mode})" do
        mode = unquote(mode)
        assert mismatch("", Bep3.run("", order(mode)), mode) == nil

        mismatches =
          [{"", Bep3.start()}]
          |> Stream.iterate(&Bep3.extend(&1, @representatives, order(mode)))
          |> Stream.take(@depth)
          |> Enum.flat_map(fn prefixes -> in_parallel(prefixes, &try_every_byte(&1, mode)) end)

        assert mismatches == []
      end

      # Length bounds what the previous test can reach. This one instead
      # visits every combination of control and enclosing containers, tries
      # every byte there, and then probes which state that led to.
      test "agrees with the model in every state, after every byte (#{mode})" do
        mode = unquote(mode)
        states = Bep3.states(@representatives, order(mode))
        assert length(states) == 255

        mismatches =
          in_parallel(states, fn {prefix, config} ->
            for byte <- 0..255,
                next = Bep3.step(config, byte, order(mode)),
                probe <- if(elem(next, 0) == :dead, do: [""], else: Bep3.probes(next)),
                input = <<prefix::binary, byte, probe::binary>>,
                mismatch = mismatch(input, Bep3.run(input, order(mode)), mode),
                do: mismatch
          end)

        assert mismatches == []
      end

      test "applies :keys and :strings without changing the language (#{mode})" do
        mode = unquote(mode)

        for {word, value} <- Bep3.words(@representatives, 8, order(mode)),
            strings <- [:reference, :copy] do
          options = [dicts: mode, strings: strings, keys: &{:key, &1}]
          assert Bento.decode(word, options) == {:ok, Bep3.term(value, mode, &{:key, &1})}
        end
      end
    end

    # The states above are at most four containers deep. These are all nestings
    # of up to 10, and some of 1,000.
    test "agrees with the model on nested containers" do
      short = Enum.flat_map(1..10, &nestings/1)
      long = for kinds <- [[:list], [:dict], [:list, :dict]], do: repeat(kinds, 1_000)

      for nesting <- short ++ long,
          siblings? <- [false, true],
          value = nest(nesting, siblings?),
          input = Bep3.encode(value),
          cut = binary_part(input, 0, byte_size(input) - 1),
          mode <- @modes do
        assert mismatch(input, {:accept, value}, mode) == nil
        assert mismatch(cut, :incomplete, mode) == nil
        assert mismatch(input <> "e", {:reject, byte_size(input), :trailing_data}, mode) == nil
      end
    end

    # The sweeps above only reach containers with a few entries.
    test "containers keep every entry, in order" do
      for size <- Enum.concat(0..40, [1_000]), numbers = Enum.to_list(1..size//1) do
        ascending = for n <- numbers, do: {String.pad_leading("#{n}", 4, "0"), n}
        repeating = for n <- numbers, do: {"#{rem(n, 7)}", n}

        for {pairs, modes} <- [
              {ascending, @modes},
              {Enum.reverse(ascending), [:lenient, :ordered]},
              {repeating, [:lenient, :ordered]}
            ],
            value <- [numbers, {:dict, pairs}, [{:dict, pairs}, numbers, {:dict, pairs}]],
            mode <- modes do
          assert mismatch(Bep3.encode(value), {:accept, value}, mode) == nil
        end
      end
    end

    test "decode_prefix/2 stops exactly where the model says the value ends" do
      for {word, value} <- Bep3.words(@representatives, 6),
          rest <- ["", "e", "i1e", "0:", <<0>>] do
        assert Bento.decode_prefix(word <> rest) == {:ok, Bep3.term(value, :strict), rest}
      end
    end

    test "integers have the right value" do
      near_powers = for e <- [27, 28, 31, 32, 59, 60, 63, 64, 128], d <- -2..2, do: 2 ** e + d
      long = for digits <- 1..1024, do: 10 ** digits - 1

      for n <- Enum.concat([0..20_000, near_powers, long]), n <- [n, -n] do
        encoding = Bep3.encode(n)
        assert Bep3.run(encoding) == {:accept, n}
        assert Bento.decode(encoding) == {:ok, n}
      end
    end

    # The two places where the decoder leaves the model. BEP-3 says that
    # "integers have no size limitation"; Bento documents one.
    test "integers stop at 1024 digits" do
      for digits <- [1024, 1025, 1026, 5000], sign <- ["", "-"] do
        number = sign <> String.duplicate("9", digits)
        assert {:accept, value} = Bep3.run("i#{number}e")

        if digits == 1024 do
          assert Bento.decode("i#{number}e") == {:ok, value}
        else
          assert {:error, error} = Bento.decode("i#{number}e")
          assert {error.position, error.token} == {1, binary_part(number, 0, 32)}
        end
      end
    end

    # No input could be long enough, so these are refused either way. Bento
    # does so at the 17th digit instead of at the end.
    test "string lengths stop at 16 digits" do
      for digits <- 1..30, first <- ["1", "9"] do
        length = first <> String.duplicate("0", digits - 1)
        assert {:error, %{position: position}} = Bento.decode(length <> ":")
        assert position == if(digits <= 16, do: digits + 1, else: 16)
      end
    end

    test "strings take exactly their declared length" do
      for length <- Enum.concat(0..2_000, [65_535, 65_536, 1_000_000]) do
        string = :binary.copy("x", length)
        encoding = "#{length}:" <> string

        assert Bento.decode(encoding) == {:ok, string}
        assert {:error, %{position: position}} = Bento.decode(encoding <> "x")
        assert position == byte_size(encoding)

        if length > 0 do
          cut = binary_part(encoding, 0, byte_size(encoding) - 1)
          assert {:error, %{position: position, token: nil}} = Bento.decode(cut)
          assert position == byte_size(cut)
        end
      end
    end

    # `:keys` must not matter: it is the raw keys that are ordered.
    # BEP-52: "strings including dictionary keys are arbitrary byte
    # sequences". Atoms are not, but have to be valid UTF-8 of up to 255
    # characters.
    test "keys that cannot be atoms are errors at their position" do
      bytes = for byte <- 0..255, do: <<byte>>
      long = for size <- 254..257, char <- ["a", "é", "𝄞"], do: String.duplicate(char, size)

      for key <- ["", "é", "a" <> <<0xFF>>] ++ bytes ++ long, keys <- [:atoms, :atoms!] do
        got = Bento.decode(Bep3.encode({:dict, [{key, 1}]}), keys: keys)

        if String.valid?(key) and length(String.to_charlist(key)) <= 255 do
          assert got == {:ok, %{String.to_atom(key) => 1}}
        else
          offset = byte_size("d#{byte_size(key)}:")
          assert {:error, %Bento.SyntaxError{position: ^offset}} = got
        end
      end
    end

    test "keys are ordered as raw strings" do
      short = ["" | for(b <- 0..255, do: <<b>>)]
      edges = [0, ?A, ?a, 0x7F, 0x80, 0xFF]
      longer = for(a <- edges, b <- edges, do: <<a, b>>) ++ for a <- edges, do: <<?a, ?a, a>>

      wrong =
        for pool <- [short, ["" | longer]],
            a <- pool,
            b <- pool,
            input = Bep3.encode({:dict, [{a, 0}, {b, 0}]}),
            verdict = Bep3.run(input),
            match?({:accept, _}, verdict) != Bep3.ascending?(a, b) or
              mismatch(input, verdict, :strict) != nil or
              match?({:ok, _}, Bento.decode(input, keys: &{:key, &1})) != Bep3.ascending?(a, b),
            do: {a, b}

      assert wrong == []
    end
  end

  describe "encoder" do
    # Values with what they must encode to, as a model value, or `:error`
    # where bencoding has no counterpart.
    @values [
      {0, 0},
      {-7, -7},
      {2 ** 200, 2 ** 200},
      {"", ""},
      {"spam", "spam"},
      {<<0xFF, 0>>, <<0xFF, 0>>},
      {"i1e", "i1e"},
      {:foo, "foo"},
      {:é, "é"},
      {[nil], ["null"]},
      {true, "true"},
      {false, "false"},
      {[], []},
      {[1, [2]], [1, [2]]},
      {%{}, {:dict, []}},
      {%{"b" => 1, :a => 2, "aa" => 3}, {:dict, [{"a", 2}, {"aa", 3}, {"b", 1}]}},
      {Range.new(1, 5, 2), [1, 3, 5]},
      {OrderedDict.new([{"b", 1}, {"a", 2}]), {:dict, [{"b", 1}, {"a", 2}]}},
      {OrderedDict.new([{:a, 1}, {"a", 2}]), {:dict, [{"a", 1}, {"a", 2}]}},
      {Fragment.new("i5e"), 5},
      {%{:a => 1, "a" => 2}, :error},
      {%{1 => 1}, :error},
      {%{1.0 => 1}, :error},
      {%{{:a} => 1}, :error},
      {%{<<1::3>> => 1}, :error},
      {1.5, :error},
      {{1, 2}, :error},
      {<<1::3>>, :error},
      {[a: 1], :error},
      {[1 | 2], :error},
      {["a" | "b"], :error},
      {OrderedDict.new([{1, 1}]), :error},
      {OrderedDict.new([:a]), :error},
      {OrderedDict.new([{"a", 1}, :b]), :error}
    ]

    test "emits the one permitted encoding, or a clean error, for every type everywhere" do
      runtime_values = [
        {%Plain{}, {:dict, [{"a", 1}, {"b", "x"}]}},
        {%Derived{}, {:dict, [{"a", "null"}, {"mm", "m"}, {"z", 1}]}},
        {%DerivedWithoutNil{}, {:dict, [{"mm", "m"}, {"z", 1}]}},
        {Stream.take([1, 2, 3], 2), [1, 2]},
        {&is_nil/1, :error},
        {self(), :error},
        {hd(Port.list()), :error},
        {make_ref(), :error}
      ]

      for {value, model} <- @values ++ runtime_values, {wrap, wrap_model} <- positions() do
        case model do
          :error -> assert {:error, %Bento.EncodeError{}} = Bento.encode(wrap.(value))
          model -> assert Bento.encode(wrap.(value)) == {:ok, Bep3.encode(wrap_model.(model))}
        end
      end

      # `Bento.encode/2` only consults the protocol for custom types.
      for {value, model} <- @values ++ runtime_values do
        case model do
          :error -> assert_raise Bento.EncodeError, fn -> Bento.Encoder.encode(value) end
          model -> assert IO.iodata_to_binary(Bento.Encoder.encode(value)) == Bep3.encode(model)
        end
      end
    end

    test "sorts every pair of keys, and refuses pairs that become equal" do
      keys = ["", "a", "b", "aa", "B", "nil", <<0>>, <<0xFF>>, "é", :a, :b, :aa, :B, :é, nil, :""]

      for a <- keys, b <- keys, a !== b do
        [low, high] = Enum.sort([{to_key(a), 1}, {to_key(b), 2}])

        if elem(low, 0) == elem(high, 0) do
          assert {:error, %Bento.EncodeError{}} = Bento.encode(%{a => 1, b => 2})
        else
          assert Bento.encode(%{a => 1, b => 2}) == {:ok, Bep3.encode({:dict, [low, high]})}
        end
      end
    end
  end

  ## Comparing the decoder with the model

  defp try_every_byte({prefix, config}, mode) do
    for byte <- 0..255,
        verdict = verdict(Bep3.step(config, byte, order(mode)), byte_size(prefix)),
        mismatch = mismatch(<<prefix::binary, byte>>, verdict, mode),
        do: mismatch
  end

  defp verdict({:dead, rule}, offset), do: {:reject, offset, rule}
  defp verdict(config, _offset), do: Bep3.finish(config)

  # `nil` when both agree on acceptance, on the value, and on the offset of
  # the first byte that cannot continue a bencoded value.
  defp mismatch(input, verdict, mode) do
    expected = expected(verdict, input, mode)

    got =
      case Bento.decode(input, dicts: mode) do
        {:ok, value} -> {:ok, value}
        {:error, error} -> {:error, error.position, error.token}
      end

    cond do
      got !== expected -> {input, expected: expected, got: got}
      mode != :lenient and not reencodes?(got, input) -> {input, :reencoded_differently}
      true -> nil
    end
  end

  defp expected({:accept, value}, _input, mode), do: {:ok, Bep3.term(value, mode)}
  defp expected(:incomplete, input, _mode), do: {:error, byte_size(input), nil}

  # Bento checks a key once it is complete, and points at its content.
  defp expected({:reject, offset, {:key_order, key}}, _input, _mode),
    do: {:error, offset + 1 - byte_size(key), key}

  defp expected({:reject, offset, _rule}, _input, _mode), do: {:error, offset, nil}

  defp reencodes?({:ok, value}, input), do: Bento.encode!(value) == input
  defp reencodes?(_error, _input), do: true

  defp order(:strict), do: :sorted
  defp order(_mode), do: :any

  defp in_parallel(enum, fun) do
    enum
    |> Stream.chunk_every(16)
    |> Task.async_stream(&Enum.flat_map(&1, fun), ordered: false, timeout: :infinity)
    |> Enum.flat_map(fn {:ok, results} -> results end)
  end

  ## Nested containers

  # Every way to nest this many lists and dictionaries.
  defp nestings(0), do: [[]]

  defp nestings(depth),
    do: for(rest <- nestings(depth - 1), kind <- [:list, :dict], do: [kind | rest])

  defp repeat(kinds, depth), do: kinds |> Stream.cycle() |> Enum.take(depth)

  # Siblings are other values before and after the nested one.
  defp nest(kinds, siblings?) do
    Enum.reduce(kinds, "x", fn
      :list, value when siblings? -> [0, value, 1]
      :list, value -> [value]
      :dict, value when siblings? -> {:dict, [{"a", 0}, {"b", value}, {"c", 1}]}
      :dict, value -> {:dict, [{"b", value}]}
    end)
  end

  ## Encoder helpers

  # Every place a value can sit, with the same wrapping of its model value.
  defp positions do
    [
      {& &1, & &1},
      {&[&1], &[&1]},
      {&[&1, 0], &[&1, 0]},
      {&[0, &1], &[0, &1]},
      {&%{"k" => &1}, &{:dict, [{"k", &1}]}},
      {&%{"a" => 0, z: &1}, &{:dict, [{"a", 0}, {"z", &1}]}},
      {&OrderedDict.new([{"k", &1}]), &{:dict, [{"k", &1}]}},
      {&%Plain{b: &1}, &{:dict, [{"a", 1}, {"b", &1}]}},
      {&%Derived{mm: &1}, &{:dict, [{"a", "null"}, {"mm", &1}, {"z", 1}]}},
      {&%DerivedWithoutNil{mm: &1}, &{:dict, [{"mm", &1}, {"z", 1}]}},
      {&Stream.map([&1], fn x -> x end), &[&1]},
      {&[%{"k" => [&1]}], &[{:dict, [{"k", [&1]}]}]}
    ]
  end

  defp to_key(key) when is_atom(key), do: Atom.to_string(key)
  defp to_key(key), do: key

  ## Model helpers

  # What decides which bytes may follow. Without key order that is not
  # affected by the values read so far.
  defp context({control, stack}), do: {phase(control), Enum.map(stack, &elem(&1, 0))}

  defp phase({:str, left, _}), do: {:str, left}
  defp phase(control) when is_tuple(control), do: {elem(control, 0)}
  defp phase(control), do: control

  defp answer(config, probe) do
    case Bep3.run(probe, :any, config) do
      {:accept, _value} -> :accept
      verdict -> verdict
    end
  end

  defp only_bytes?({:dict, pairs}, bytes) do
    Enum.all?(pairs, fn {key, value} -> only_bytes?(key, bytes) and only_bytes?(value, bytes) end)
  end

  defp only_bytes?(list, bytes) when is_list(list), do: Enum.all?(list, &only_bytes?(&1, bytes))

  defp only_bytes?(string, bytes) when is_binary(string),
    do: string |> :binary.bin_to_list() |> Enum.all?(&(&1 in bytes))

  defp only_bytes?(_integer, _bytes), do: true
end
