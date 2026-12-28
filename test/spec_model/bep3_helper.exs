defmodule Bento.SpecModel.Bep3 do
  @moduledoc """
  BEP-3 bencoding as an executable specification.

  `step/3` is a pushdown automaton transcribed from the "bencoding" section
  of BEP-3. It was written from the BEP text rather than from
  `Bento.Parser`, so that the two can be compared. `Grammar`, below, is a
  second, generative formulation used to check this one.

  A configuration is `{control, stack}`.

  Controls:

    * `:value` - a value must start here
    * `:item` - in a list: a value, or the closing `e`
    * `:key` - in a dictionary: a key, or the closing `e`
    * `:int`, `:int_minus`, `:int_zero`, `{:int, sign, n}` - in an integer
    * `:len_zero`, `{:len, n}` - in a string's length prefix
    * `{:str, n, read}` - in a string's content, `n` bytes outstanding
    * `{:done, value}` - a complete top-level value

  Frames:

    * `{:list, items}` - an open list
    * `{:dict, last_key, pairs}` - an open dictionary, between pairs
    * `{:pair, key, pairs}` - an open dictionary whose `key` awaits a value

  Items and pairs are accumulated in reverse. A finished dictionary is
  `{:dict, pairs}`, in wire order.
  """

  @value_controls [:value, :item]
  @string_controls [:value, :item, :key]

  @doc """
  Bytes standing for all 256 when prefixes are extended: the grammar's own
  characters, enough digits to vary lengths, and a byte sorting after them
  all. Any other digit or content byte behaves like one of these.
  """
  def representatives, do: ~c"ilde-:0129" ++ [0xFF]

  def start, do: {:value, []}

  @doc """
  Consumes one byte. Returns the next configuration, or `{:dead, rule}` if
  the byte breaks a rule. That is the first byte that no valid input can have
  there, except that the order of keys is only checked once a key is complete.

  `order` is `:sorted` to require BEP-3's key order, `:any` to ignore it.
  """
  def step(config, byte, order \\ :sorted)

  # "Integers are represented by an 'i' followed by the number in base 10
  # followed by an 'e'." / "Lists are encoded as an 'l' ..." /
  # "Dictionaries are encoded as a 'd' ..."
  def step({c, stack}, ?i, _) when c in @value_controls, do: {:int, stack}
  def step({c, stack}, ?l, _) when c in @value_controls, do: {:item, [{:list, []} | stack]}
  def step({c, stack}, ?d, _) when c in @value_controls, do: {:key, [{:dict, nil, []} | stack]}

  # "Strings are length-prefixed base ten followed by a colon and the
  # string." / "Keys must be strings"
  def step({c, stack}, ?0, _) when c in @string_controls, do: {:len_zero, stack}

  def step({c, stack}, b, _) when c in @string_controls and b in ?1..?9,
    do: {{:len, b - ?0}, stack}

  def step({:item, [{:list, items} | stack]}, ?e, _), do: complete(Enum.reverse(items), stack)

  def step({:key, [{:dict, _, pairs} | stack]}, ?e, _),
    do: complete({:dict, Enum.reverse(pairs)}, stack)

  def step({:value, _}, _, _), do: {:dead, :value_expected}
  def step({:item, _}, _, _), do: {:dead, :value_or_end_expected}
  def step({:key, _}, _, _), do: {:dead, :key_must_be_string}

  def step({:int, stack}, ?-, _), do: {:int_minus, stack}
  def step({:int, stack}, ?0, _), do: {:int_zero, stack}
  def step({:int, stack}, b, _) when b in ?1..?9, do: {{:int, 1, b - ?0}, stack}
  def step({:int, _}, _, _), do: {:dead, :digit_expected}

  # "i-0e is invalid."
  def step({:int_minus, stack}, b, _) when b in ?1..?9, do: {{:int, -1, b - ?0}, stack}
  def step({:int_minus, _}, ?0, _), do: {:dead, :negative_zero}
  def step({:int_minus, _}, _, _), do: {:dead, :digit_expected}

  # "All encodings with a leading zero, such as i03e, are invalid, other
  # than i0e, which of course corresponds to 0."
  def step({:int_zero, stack}, ?e, _), do: complete(0, stack)
  def step({:int_zero, _}, b, _) when b in ?0..?9, do: {:dead, :integer_leading_zero}
  def step({:int_zero, _}, _, _), do: {:dead, :integer_end_expected}

  # "Integers have no size limitation."
  def step({{:int, sign, n}, stack}, b, _) when b in ?0..?9,
    do: {{:int, sign, n * 10 + (b - ?0)}, stack}

  def step({{:int, sign, n}, stack}, ?e, _), do: complete(sign * n, stack)
  def step({{:int, _, _}, _}, _, _), do: {:dead, :integer_end_expected}

  # BEP-3 has no explicit leading-zero rule for string lengths. Its infohash
  # section does say that decoding and re-encoding fully validated input is
  # the identity, which only holds if "03:foo" is invalid.
  def step({:len_zero, stack}, ?:, order), do: string("", stack, order)
  def step({:len_zero, _}, b, _) when b in ?0..?9, do: {:dead, :length_leading_zero}
  def step({:len_zero, _}, _, _), do: {:dead, :colon_expected}
  def step({{:len, n}, stack}, b, _) when b in ?0..?9, do: {{:len, n * 10 + (b - ?0)}, stack}
  def step({{:len, n}, stack}, ?:, _), do: {{:str, n, ""}, stack}
  def step({{:len, _}, _}, _, _), do: {:dead, :colon_expected}

  def step({{:str, 1, read}, stack}, b, order), do: string(<<read::binary, b>>, stack, order)
  def step({{:str, n, read}, stack}, b, _), do: {{:str, n - 1, <<read::binary, b>>}, stack}

  def step({{:done, _}, _}, _, _), do: {:dead, :trailing_data}

  # A string read directly inside a `:dict` frame is a key. "Keys must ...
  # appear in sorted order (sorted as raw strings, not alphanumerics)."
  defp string(key, [{:dict, last, pairs} | stack], order) do
    if order == :any or last == nil or ascending?(last, key),
      do: {:value, [{:pair, key, pairs} | stack]},
      else: {:dead, {:key_order, key}}
  end

  defp string(string, stack, _order), do: complete(string, stack)

  defp complete(value, []), do: {{:done, value}, []}

  defp complete(value, [{:list, items} | stack]),
    do: {:item, [{:list, [value | items]} | stack]}

  defp complete(value, [{:pair, key, pairs} | stack]),
    do: {:key, [{:dict, key, [{key, value} | pairs]} | stack]}

  @doc "Strict raw-byte order, spelled out rather than borrowed from the runtime."
  def ascending?(<<a, rest_a::binary>>, <<b, rest_b::binary>>),
    do: a < b or (a == b and ascending?(rest_a, rest_b))

  def ascending?("", <<_, _::binary>>), do: true
  def ascending?(_, ""), do: false

  @doc """
  Reads `input` from a configuration: `{:accept, value}`, `:incomplete` or
  `{:reject, offset, rule}`.
  """
  def run(input, order \\ :sorted, config \\ start()), do: run(input, 0, config, order)

  defp run(<<byte, rest::binary>>, offset, config, order) do
    case step(config, byte, order) do
      {:dead, rule} -> {:reject, offset, rule}
      next -> run(rest, offset + 1, next, order)
    end
  end

  defp run("", _offset, config, _order), do: finish(config)

  @doc "The verdict when the input ends in this configuration."
  def finish({{:done, value}, []}), do: {:accept, value}
  def finish(_config), do: :incomplete

  @doc "A shortest suffix that would complete the value, closing every open container."
  def completion({control, stack}), do: tail(control, stack)

  defp tail({:done, _}, _), do: ""
  defp tail(:value, stack), do: "0:" <> close(stack)
  defp tail(control, stack) when control in [:item, :key], do: "e" <> close(tl(stack))
  defp tail(:int, stack), do: "0e" <> close(stack)
  defp tail(:int_minus, stack), do: "1e" <> close(stack)
  defp tail(:int_zero, stack), do: "e" <> close(stack)
  defp tail({:int, _, _}, stack), do: "e" <> close(stack)
  defp tail(:len_zero, stack), do: ":" <> after_string(stack)
  defp tail({:len, n}, stack), do: ":" <> tail({:str, n, ""}, stack)
  defp tail({:str, n, _}, stack), do: String.duplicate(<<0xFF>>, n) <> after_string(stack)

  # A completed key still needs a value.
  defp after_string([{:dict, _, _} | _] = stack), do: "0:" <> close(stack)
  defp after_string(stack), do: close(stack)

  defp close(stack), do: String.duplicate("e", length(stack))

  @doc """
  The Elixir term Bento documents for a model value under each `:dicts`
  mode, with `key` applied to every dictionary key.
  """
  def term(value, mode, key \\ & &1)

  def term({:dict, pairs}, :ordered, key) do
    %Bento.OrderedDict{values: for({k, v} <- pairs, do: {key.(k), term(v, :ordered, key)})}
  end

  # `:lenient` documents that the first of several equal keys wins.
  def term({:dict, pairs}, mode, key) do
    Enum.reduce(pairs, %{}, fn {k, v}, map -> Map.put_new(map, key.(k), term(v, mode, key)) end)
  end

  def term(list, mode, key) when is_list(list), do: Enum.map(list, &term(&1, mode, key))
  def term(value, _mode, _key), do: value

  @doc "The one encoding BEP-3 permits for a model value."
  def encode(value), do: value |> encoding() |> IO.iodata_to_binary()

  defp encoding(int) when is_integer(int), do: [?i, :erlang.integer_to_list(int), ?e]
  defp encoding(str) when is_binary(str), do: [:erlang.integer_to_list(byte_size(str)), ?:, str]
  defp encoding(list) when is_list(list), do: [?l, Enum.map(list, &encoding/1), ?e]

  defp encoding({:dict, pairs}),
    do: [?d, Enum.map(pairs, fn {key, value} -> [encoding(key), encoding(value)] end), ?e]

  @doc """
  Every live configuration one byte from `alphabet` away from the given
  `{prefix, configuration}` pairs, with its prefix.
  """
  def extend(configs, alphabet, order) do
    for {prefix, config} <- configs,
        byte <- alphabet,
        next = step(config, byte, order),
        elem(next, 0) != :dead,
        do: {<<prefix::binary, byte>>, next}
  end

  @doc """
  The shortest `{prefix, configuration}` reaching each abstract state.

  Configurations are infinite in number. What decides which bytes may
  follow is not: the control, the two innermost containers (a value that
  ends hands over to the container around it), and whether there are more
  containers around those.
  """
  def states(alphabet, order), do: states([{"", start()}], %{}, alphabet, order)

  defp states([], seen, _alphabet, _order), do: Map.values(seen)

  defp states([{_, config} = entry | queue], seen, alphabet, order) do
    state = abstract(config)

    if Map.has_key?(seen, state) do
      states(queue, seen, alphabet, order)
    else
      next = extend([entry], alphabet, order)
      states(queue ++ next, Map.put(seen, state, entry), alphabet, order)
    end
  end

  defp abstract({control, stack}) do
    {innermost, around} = Enum.split(stack, 2)
    {abstract_control(control), Enum.map(innermost, &abstract_frame/1), around != []}
  end

  defp abstract_control({:int, sign, _}), do: {:int, sign}
  defp abstract_control({:str, left, _}), do: {:str, min(left, 2)}
  defp abstract_control(control) when is_tuple(control), do: elem(control, 0)
  defp abstract_control(control), do: control

  defp abstract_frame({:list, items}), do: {:list, items == []}
  defp abstract_frame({:dict, last, _}), do: {:dict, last == nil}
  defp abstract_frame({:pair, _, _}), do: :pair

  @doc """
  Suffixes that between them reveal which state a parser is in.

  They follow the shortest completion for a while and then try what tells
  one context from another: a value, an end, a first key, a later key.
  """
  def probes(config) do
    completion = completion(config)

    for length <- 0..byte_size(completion),
        probe <- ["", "i", "e", "0:", "1:"],
        uniq: true,
        do: binary_part(completion, 0, length) <> probe
  end

  @doc "Every well-formed encoding of up to `max` bytes that uses only `alphabet`."
  def words(alphabet, max, order \\ :sorted), do: words([{"", start()}], alphabet, max, order, [])

  defp words(_configs, _alphabet, 0, _order, acc), do: acc |> Enum.reverse() |> Enum.concat()

  defp words(configs, alphabet, left, order, acc) do
    next =
      for {_, config} = entry <- extend(configs, alphabet, order),
          byte_size(completion(config)) < left,
          do: entry

    accepted = for {word, {{:done, value}, []}} <- next, do: {word, value}
    words(next, alphabet, left - 1, order, [accepted | acc])
  end
end

defmodule Bento.SpecModel.Grammar do
  @moduledoc """
  The BEP-3 language generated top-down from its grammar.

  `values/2` lists every canonical encoding of exactly `size` bytes with its
  value. It shares no code with the automaton in `Bento.SpecModel.Bep3`
  except key order, so agreement between the two is evidence that the model
  itself is right.
  """

  alias Bento.SpecModel.Bep3

  @doc "`content` lists the bytes strings may contain, `digits` the digits numerals may use."
  def new(content, digits), do: %{content: content, digits: digits}

  def values(_grammar, size) when size < 2, do: []

  def values(grammar, size) do
    memo({:values, size}, fn ->
      integers(grammar, size) ++
        strings(grammar, size) ++
        for({s, items} <- sequences(grammar, size - 2), do: {"l" <> s <> "e", items}) ++
        for({s, pairs} <- pairs(grammar, size - 2, nil), do: {"d" <> s <> "e", {:dict, pairs}})
    end)
  end

  defp integers(_grammar, size) when size < 3, do: []

  defp integers(grammar, size) do
    zero = if size == 3, do: [{"i0e", 0}], else: []
    positive = for {s, n} <- numerals(grammar, size - 2), do: {"i" <> s <> "e", n}
    negative = for {s, n} <- numerals(grammar, size - 3), do: {"i-" <> s <> "e", -n}
    zero ++ positive ++ negative
  end

  # Numerals of exactly `size` digits, without a leading zero.
  defp numerals(_grammar, size) when size < 1, do: []
  defp numerals(grammar, 1), do: for(d <- grammar.digits, d != 0, do: {<<?0 + d>>, d})

  defp numerals(grammar, size) do
    for {s, n} <- numerals(grammar, size - 1),
        d <- grammar.digits,
        do: {<<s::binary, ?0 + d>>, n * 10 + d}
  end

  defp strings(grammar, size) do
    memo({:strings, size}, fn ->
      for length <- 0..(size - 2)//1,
          prefix = "#{length}:",
          byte_size(prefix) + length == size,
          Enum.all?(Integer.digits(length), &(&1 in grammar.digits)),
          content <- contents(grammar, length),
          do: {prefix <> content, content}
    end)
  end

  defp contents(_grammar, 0), do: [""]

  defp contents(grammar, size),
    do: for(s <- contents(grammar, size - 1), b <- grammar.content, do: <<s::binary, b>>)

  defp sequences(_grammar, 0), do: [{"", []}]
  defp sequences(_grammar, size) when size < 2, do: []

  defp sequences(grammar, size) do
    memo({:sequences, size}, fn ->
      for first <- 2..size//1,
          {s, value} <- values(grammar, first),
          {rest, values} <- sequences(grammar, size - first),
          do: {s <> rest, [value | values]}
    end)
  end

  defp pairs(_grammar, 0, _last), do: [{"", []}]
  defp pairs(_grammar, size, _last) when size < 4, do: []

  defp pairs(grammar, size, last) do
    for key_size <- 2..(size - 2)//1,
        {k, key} <- strings(grammar, key_size),
        last == nil or Bep3.ascending?(last, key),
        value_size <- 2..(size - key_size)//1,
        {v, value} <- values(grammar, value_size),
        {rest, pairs} <- pairs(grammar, size - key_size - value_size, key),
        do: {k <> v <> rest, [{key, value} | pairs]}
  end

  defp memo(key, fun) do
    case Process.get({__MODULE__, key}) do
      nil -> tap(fun.(), &Process.put({__MODULE__, key}, &1))
      value -> value
    end
  end
end
