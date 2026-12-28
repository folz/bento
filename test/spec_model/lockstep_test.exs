Code.require_file("bep3_helper.exs", __DIR__)

defmodule Bento.SpecModel.LockstepTest do
  @moduledoc """
  Follows the parser's private functions step by step against the model.

  Every local call `Bento.Parser` makes is traced. After each byte the
  parser's position, stack and accumulated values must be the model's.
  `bencoding_test.exs` establishes the same from the outside; this shows
  that nothing is going on inside that the model does not account for. It
  does not look at the result, so it needs the other tests as well.

  It depends on the parser's internals: `position/2` has to be rewritten
  along with them. Hence it only runs on request, with
  `mix test --only lockstep`.
  """

  use ExUnit.Case, async: false

  alias Bento.SpecModel.Bep3

  @moduletag :lockstep
  @moduletag timeout: :infinity

  # The parser's stack tags.
  @terminate 0
  @list 1
  @dict_key 2
  @dict_value 3

  # Take the same arguments as the functions that read a byte, but only hand
  # over from a finished key or value to what follows it.
  @between_bytes [:dict_pair, :dict_commit]

  setup do
    Code.ensure_loaded!(Bento.Parser)
    :erlang.trace_pattern({Bento.Parser, :_, :_}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({Bento.Parser, :_, :_}, false, [:local]) end)
  end

  for {mode, order} <- [strict: :sorted, ordered: :any, lenient: :any] do
    test "the parser is in the model's state after every byte (#{mode})" do
      {mode, order} = {unquote(mode), unquote(order)}
      states = Bep3.states(Bep3.representatives(), order)

      visited =
        states
        |> Task.async_stream(
          fn {prefix, _} ->
            for next <- ["" | Enum.map(0..255, &<<&1>>)],
                visit <- follow(prefix <> next, mode, order),
                uniq: true,
                do: visit
          end,
          ordered: false,
          timeout: :infinity
        )
        |> Enum.flat_map(fn {:ok, visits} -> visits end)
        |> Enum.uniq()
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      # Each function that reads a byte stands for one control of the model.
      # `value/5` serves two: in an empty list it also takes the closing `e`.
      assert visited == %{
               value: visited.value,
               list_cont: [:item],
               dict_key: [:key],
               integer: [:int],
               integer_negative: [:int_minus],
               integer_zero: [:int_zero],
               integer_digits: [{:int}],
               string_zero: [:len_zero],
               string_len: [{:len}],
               string_content: [{:str}],
               terminate: [{:done}]
             }

      assert Enum.sort(visited.value) == [:item, :value]
    end
  end

  # Parses `input` and compares the state at every byte. Returns which
  # functions stood for which controls.
  defp follow(input, mode, order) do
    configs = configs(input, order)

    visits =
      for {function, [_rest, ^input, _skip, _stack, _decode | _] = args} <- calls(input, mode),
          function not in @between_bytes do
        {offset, control, stack} = position(function, args)
        assert offset < tuple_size(configs), "#{function} read past the end of #{inspect(input)}"
        config = elem(configs, offset)

        assert {function, input, control, stack} ==
                 {function, input, control(config, mode), stack(config, mode)}

        {offset, function, phase(elem(config, 0))}
      end

    # Only the content of strings is read in one go. Functions may hand over
    # to another one without reading anything.
    read = for {config, offset} <- with_index(configs), not in_string?(config), do: offset
    assert {input, visits |> Enum.map(&elem(&1, 0)) |> Enum.dedup()} == {input, read}

    for {_offset, function, phase} <- visits, do: {function, phase}
  end

  defp with_index(configs), do: configs |> Tuple.to_list() |> Enum.with_index()

  defp in_string?({{:str, _, read}, _}), do: read != ""
  defp in_string?(_config), do: false

  defp configs(input, order) do
    input
    |> :binary.bin_to_list()
    |> Enum.reduce_while([Bep3.start()], fn byte, [config | _] = configs ->
      case Bep3.step(config, byte, order) do
        {:dead, _rule} -> {:halt, configs}
        next -> {:cont, [next | configs]}
      end
    end)
    |> Enum.reverse()
    |> List.to_tuple()
  end

  # What the arguments of a parser function say about how many bytes it has
  # read, what it is in the middle of, and what encloses that.
  defp position(function, [_rest, input, skip, stack, _decode | more]) do
    case {function, stack, more} do
      {:value, [@list | _], []} ->
        {skip, :item, frames(stack)}

      {:value, _, []} ->
        {skip, :value, frames(stack)}

      {:list_cont, [items | stack], [item]} ->
        {skip, :item, frames([@list, [item | items] | stack])}

      {:dict_key, _, []} ->
        {skip, :key, frames([@dict_key | stack])}

      {:integer, _, []} ->
        {skip, :int, frames(stack)}

      {:integer_negative, _, []} ->
        {skip + 1, :int_minus, frames(stack)}

      {:integer_zero, _, []} ->
        {skip + 1, :int_zero, frames(stack)}

      {:integer_digits, _, [size]} ->
        {skip + size, {:int, binary_part(input, skip, size)}, frames(stack)}

      {:string_zero, _, []} ->
        {skip + 1, :len_zero, frames(stack)}

      {:string_len, _, [length]} ->
        {skip, {:len, length}, frames(stack)}

      {:string_content, _, [length]} ->
        {skip, {:str, length}, frames(stack)}

      {:terminate, _, [value]} ->
        {skip, {:done, value}, frames([@terminate | stack])}
    end
  end

  defp frames([@terminate]), do: []
  defp frames([@list, items | stack]), do: [{:list, items} | frames(stack)]
  defp frames([@dict_key, last, pairs | stack]), do: [{:dict, last, pairs} | frames(stack)]
  defp frames([@dict_value, key, key, pairs | stack]), do: [{:pair, key, pairs} | frames(stack)]

  # The same for a configuration of the model.
  defp control({{:int, sign, digits}, _}, _mode), do: {:int, Integer.to_string(sign * digits)}
  defp control({{:str, length, ""}, _}, _mode), do: {:str, length}
  defp control({{:done, value}, _}, mode), do: {:done, Bep3.term(value, mode)}
  defp control({control, _}, _mode), do: control

  defp stack({_, stack}, mode) do
    Enum.map(stack, fn
      {:list, items} -> {:list, Enum.map(items, &Bep3.term(&1, mode))}
      {kind, key, pairs} -> {kind, key, for({k, v} <- pairs, do: {k, Bep3.term(v, mode)})}
    end)
  end

  defp phase(control) when is_tuple(control), do: {elem(control, 0)}
  defp phase(control), do: control

  ## Tracing

  defp calls(input, mode) do
    caller = self()

    pid =
      spawn_link(fn ->
        receive do: (:start -> Bento.Parser.parse(input, dicts: mode))
        send(caller, {:parsed, self()})
      end)

    :erlang.trace(pid, true, [:call, tracer: caller])
    send(pid, :start)
    receive do: ({:parsed, ^pid} -> :ok)
    delivered = :erlang.trace_delivered(pid)
    receive do: ({:trace_delivered, ^pid, ^delivered} -> :ok)
    received(pid)
  end

  defp received(pid) do
    receive do
      {:trace, ^pid, :call, {_, function, args}} -> [{function, args} | received(pid)]
    after
      0 -> []
    end
  end
end
