defmodule Joseph.Usage.JsonScan do
  @moduledoc """
  Takes a few values out of a file that holds one JSON object, by their
  paths of keys, without decoding the rest of it.

  Claude Code's state file, `.claude.json`, can hold a managed API key, the
  configuration of MCP servers and the account's email beside the few
  values the usage sources need. This reads the file a piece at a time,
  checks the whole of it against JSON's grammar, and keeps only the text
  of the values asked for. Nothing else is decoded or kept.

  It fails closed: a file that is not one well-formed JSON object, from
  its first byte to its last, gives `:error` and no values at all, and so
  does a value asked for that appears twice. A key written with escapes
  is never taken for one asked for.
  """

  @chunk 65_536

  # The longest key compared with the ones asked for.
  @key_max 256

  @doc """
  The JSON text of each path in `paths` (a list of keys, such as
  `["oauthAccount", "accountUuid"]`) that the object in the file at `path`
  has, as a map from path to text. A value longer than `max` bytes is left
  out. `:error` when the file is not one well-formed JSON object, and
  `{:error, reason}` when it cannot be read.
  """
  def values(path, paths, max \\ 1_048_576) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          read(file, initial(paths, max))
        after
          File.close(file)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp initial(paths, max) do
    %{
      targets: MapSet.new(paths),
      depth: paths |> Enum.map(&length/1) |> Enum.max(fn -> 0 end),
      max: max,
      special: :binary.compile_pattern([<<?">>, <<?\\>> | for(c <- 0..31, do: <<c>>)]),
      # How the bytes are read: :normal between tokens, or inside a
      # string, an escape, a number or a literal.
      lex: :normal,
      role: :value,
      key: nil,
      key_size: 0,
      # The containers the scan is in, innermost first.
      stack: [],
      top: :start,
      capture: nil,
      found: %{}
    }
  end

  defp read(file, state) do
    case :file.read(file, @chunk) do
      {:ok, chunk} ->
        case scan(chunk, 0, state) do
          {:ok, state} -> read(file, flush(chunk, state))
          :error -> :error
        end

      :eof ->
        finish(state)

      {:error, _reason} ->
        :error
    end
  end

  # The document must have ended: one object, then white space alone.
  defp finish(%{top: :done, lex: :normal, found: found}) do
    if Enum.any?(found, fn {_path, text} -> text == :twice end) do
      :error
    else
      {:ok, for({path, text} <- found, is_binary(text), into: %{}, do: {path, text})}
    end
  end

  defp finish(_state), do: :error

  defp scan(chunk, pos, state) when pos >= byte_size(chunk), do: {:ok, state}

  # Inside a string, skip to the next quote, backslash or control
  # character, which JSON does not allow in a string.
  defp scan(chunk, pos, %{lex: :string} = state) do
    case :binary.match(chunk, state.special, scope: {pos, byte_size(chunk) - pos}) do
      :nomatch ->
        {:ok, add_key(state, chunk, pos, byte_size(chunk))}

      {at, 1} ->
        state = add_key(state, chunk, pos, at)

        case :binary.at(chunk, at) do
          ?" -> scan(chunk, at + 1, end_string(state, chunk, at))
          ?\\ -> scan(chunk, at + 1, escape(state))
          _control -> :error
        end
    end
  end

  defp scan(chunk, pos, state) do
    case step(:binary.at(chunk, pos), chunk, pos, state) do
      {:next, state} -> scan(chunk, pos + 1, state)
      {:again, state} -> scan(chunk, pos, state)
      :error -> :error
    end
  end

  @space [?\s, ?\t, ?\n, ?\r]

  # Escapes, in a string.
  defp step(c, _chunk, _pos, %{lex: :escape} = state) when c in ~c'"\\/bfnrt',
    do: {:next, %{state | lex: :string}}

  defp step(?u, _chunk, _pos, %{lex: :escape} = state), do: {:next, %{state | lex: {:hex, 4}}}
  defp step(_c, _chunk, _pos, %{lex: :escape}), do: :error

  defp step(c, _chunk, _pos, %{lex: {:hex, n}} = state)
       when c in ?0..?9 or c in ?a..?f or c in ?A..?F,
       do: {:next, %{state | lex: if(n == 1, do: :string, else: {:hex, n - 1})}}

  defp step(_c, _chunk, _pos, %{lex: {:hex, _n}}), do: :error

  # The rest of true, false or null.
  defp step(c, chunk, pos, %{lex: {:literal, <<c, rest::binary>>}} = state) do
    if rest == "",
      do: {:next, value_done(%{state | lex: :normal}, chunk, pos + 1)},
      else: {:next, %{state | lex: {:literal, rest}}}
  end

  defp step(_c, _chunk, _pos, %{lex: {:literal, _rest}}), do: :error

  # A number ends at the byte after it, which is then read again.
  defp step(c, chunk, pos, %{lex: {:number, part}} = state) do
    case number(part, c) do
      :end when part in [:zero, :int, :frac, :exp] ->
        {:again, value_done(%{state | lex: :normal}, chunk, pos)}

      next when next in [:end, :error] ->
        :error

      next ->
        {:next, %{state | lex: {:number, next}}}
    end
  end

  defp step(c, _chunk, _pos, state) when c in @space, do: {:next, state}

  # Nothing but white space after the object.
  defp step(_c, _chunk, _pos, %{top: :done}), do: :error

  defp step(?{, chunk, pos, state) do
    with {:ok, state} <- begin_value(state, chunk, pos, :object),
         do: {:next, %{state | stack: [{:object, :key_or_end, nil} | state.stack]}}
  end

  defp step(?[, chunk, pos, state) do
    with {:ok, state} <- begin_value(state, chunk, pos, :array),
         do: {:next, %{state | stack: [{:array, :value_or_end} | state.stack]}}
  end

  defp step(?}, chunk, pos, %{stack: [{:object, phase, _key} | rest]} = state)
       when phase in [:key_or_end, :comma_or_end],
       do: {:next, value_done(%{state | stack: rest}, chunk, pos + 1)}

  defp step(?], chunk, pos, %{stack: [{:array, phase} | rest]} = state)
       when phase in [:value_or_end, :comma_or_end],
       do: {:next, value_done(%{state | stack: rest}, chunk, pos + 1)}

  defp step(?:, _chunk, _pos, %{stack: [{:object, :colon, key} | rest]} = state),
    do: {:next, %{state | stack: [{:object, :value, key} | rest]}}

  defp step(?,, _chunk, _pos, %{stack: [{:object, :comma_or_end, _key} | rest]} = state),
    do: {:next, %{state | stack: [{:object, :key, nil} | rest]}}

  defp step(?,, _chunk, _pos, %{stack: [{:array, :comma_or_end} | rest]} = state),
    do: {:next, %{state | stack: [{:array, :value} | rest]}}

  # A key, which is kept for comparing only while it could be part of a
  # path asked for.
  defp step(?", _chunk, _pos, %{stack: [{:object, phase, _key} | _]} = state)
       when phase in [:key_or_end, :key] do
    key = if length(state.stack) <= state.depth, do: [], else: :skip
    {:next, %{state | lex: :string, role: :key, key: key, key_size: 0}}
  end

  defp step(?", chunk, pos, state) do
    with {:ok, state} <- begin_value(state, chunk, pos, :scalar),
         do: {:next, %{state | lex: :string, role: :value}}
  end

  defp step(c, chunk, pos, state) when c == ?- or c in ?0..?9 do
    part =
      case c do
        ?- -> :minus
        ?0 -> :zero
        _digit -> :int
      end

    with {:ok, state} <- begin_value(state, chunk, pos, :scalar),
         do: {:next, %{state | lex: {:number, part}}}
  end

  defp step(c, chunk, pos, state) when c in ~c"tfn" do
    rest =
      case c do
        ?t -> "rue"
        ?f -> "alse"
        ?n -> "ull"
      end

    with {:ok, state} <- begin_value(state, chunk, pos, :scalar),
         do: {:next, %{state | lex: {:literal, rest}}}
  end

  defp step(_c, _chunk, _pos, _state), do: :error

  defp number(:minus, ?0), do: :zero
  defp number(:minus, c) when c in ?1..?9, do: :int
  defp number(:int, c) when c in ?0..?9, do: :int
  defp number(part, ?.) when part in [:zero, :int], do: :frac_start
  defp number(:frac_start, c) when c in ?0..?9, do: :frac
  defp number(:frac, c) when c in ?0..?9, do: :frac
  defp number(part, c) when part in [:zero, :int, :frac] and c in [?e, ?E], do: :exp_start
  defp number(:exp_start, c) when c in [?+, ?-], do: :exp_sign
  defp number(part, c) when part in [:exp_start, :exp_sign, :exp] and c in ?0..?9, do: :exp
  defp number(_part, c) when c in [?\s, ?\t, ?\n, ?\r, ?,, ?], ?}], do: :end
  defp number(_part, _c), do: :error

  # Where a value may start: the document is one object, and inside it a
  # value comes after a key's colon or in an array.
  defp begin_value(%{stack: [], top: :start} = state, chunk, pos, :object),
    do: {:ok, capture(state, chunk, pos)}

  defp begin_value(%{stack: [{:object, :value, _key} | _]} = state, chunk, pos, _kind),
    do: {:ok, capture(state, chunk, pos)}

  defp begin_value(%{stack: [{:array, phase} | _]} = state, chunk, pos, _kind)
       when phase in [:value, :value_or_end],
       do: {:ok, capture(state, chunk, pos)}

  defp begin_value(_state, _chunk, _pos, _kind), do: :error

  # A value starting at a path asked for is taken from here.
  defp capture(%{capture: nil} = state, _chunk, pos) do
    path = if length(state.stack) <= state.depth, do: path(state.stack)

    if path != nil and MapSet.member?(state.targets, path),
      do: %{
        state
        | capture: %{path: path, depth: length(state.stack), parts: [], start: pos, size: 0}
      },
      else: state
  end

  defp capture(state, _chunk, _pos), do: state

  # The keys of the objects the scan is in, outermost first; nil when it
  # is in an array or under a key that was not kept.
  defp path(stack) do
    Enum.reduce_while(stack, [], fn
      {:object, _phase, key}, path when is_binary(key) -> {:cont, [key | path]}
      _frame, _path -> {:halt, nil}
    end)
  end

  defp value_done(state, chunk, stop) do
    state = finish_capture(state, chunk, stop)

    case state.stack do
      [] -> %{state | top: :done}
      [{:object, :value, key} | rest] -> %{state | stack: [{:object, :comma_or_end, key} | rest]}
      [{:array, _phase} | rest] -> %{state | stack: [{:array, :comma_or_end} | rest]}
    end
  end

  defp finish_capture(%{capture: %{depth: depth} = capture} = state, chunk, stop)
       when depth == length(state.stack) do
    size = capture.size + stop - capture.start

    text =
      cond do
        Map.has_key?(state.found, capture.path) -> :twice
        capture.parts == nil or size > state.max -> :too_long
        true -> IO.iodata_to_binary([capture.parts, slice(chunk, capture.start, stop)])
      end

    %{state | capture: nil, found: Map.put(state.found, capture.path, text)}
  end

  defp finish_capture(state, _chunk, _stop), do: state

  defp end_string(%{role: :key, stack: [{:object, _phase, _} | rest]} = state, _chunk, _at) do
    key = if is_list(state.key), do: IO.iodata_to_binary(state.key)
    %{state | lex: :normal, key: nil, stack: [{:object, :colon, key} | rest]}
  end

  defp end_string(state, chunk, at), do: value_done(%{state | lex: :normal}, chunk, at + 1)

  # A key with an escape in it is not compared.
  defp escape(%{role: :key} = state), do: %{state | lex: :escape, key: :skip}
  defp escape(state), do: %{state | lex: :escape}

  defp add_key(%{role: :key, key: key} = state, chunk, from, to) when is_list(key) do
    size = state.key_size + to - from

    if size > @key_max,
      do: %{state | key: :skip},
      else: %{state | key: [key, slice(chunk, from, to)], key_size: size}
  end

  defp add_key(state, _chunk, _from, _to), do: state

  # At the end of a piece, what is being taken so far is kept, and the
  # next piece is taken from its start.
  defp flush(chunk, %{capture: %{parts: parts} = capture} = state) when parts != nil do
    size = capture.size + byte_size(chunk) - capture.start

    parts =
      if size > state.max,
        do: nil,
        else: [parts, slice(chunk, capture.start, byte_size(chunk))]

    %{state | capture: %{capture | parts: parts, start: 0, size: size}}
  end

  defp flush(_chunk, %{capture: %{} = capture} = state),
    do: %{state | capture: %{capture | start: 0}}

  defp flush(_chunk, state), do: state

  defp slice(chunk, from, to), do: binary_part(chunk, from, to - from)
end
