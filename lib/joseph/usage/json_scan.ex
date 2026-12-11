defmodule Joseph.Usage.JsonScan do
  @moduledoc """
  Takes the values of a few top-level keys out of a file that holds one
  JSON object, without decoding the rest of it.

  Claude Code's state file, `.claude.json`, can hold a managed API key and
  the configuration of MCP servers beside the two values the usage
  sources need. This reads the file through once, a piece at a time, and
  keeps only the text of the values asked for. Nothing else is decoded,
  kept or logged, and reading stops once every key asked for is found.
  """

  @chunk 65_536

  @doc """
  The text of each of `keys` that is a key of the object in the file at
  `path`, as a map from key to JSON text, which is at most `max` bytes
  (a longer value is left out). `{:error, reason}` when the file cannot be
  read. A file that is not a JSON object gives what was found before the
  scan lost its way, which `Jason.decode/1` will then refuse.
  """
  def top_level(path, keys, max \\ 1_048_576) do
    wanted = MapSet.new(keys)

    case File.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          {:ok, read(file, initial(wanted, max))}
        after
          File.close(file)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp initial(wanted, max) do
    %{
      wanted: wanted,
      max: max,
      phase: :start,
      depth: 0,
      string: false,
      escape: false,
      key: [],
      key_size: 0,
      capture: nil,
      size: 0,
      found: %{}
    }
  end

  defp read(file, state) do
    case :file.read(file, @chunk) do
      {:ok, chunk} ->
        state = scan(chunk, chunk, 0, state)

        if state.phase == :done,
          do: state.found,
          else: read(file, flush(chunk, state))

      _eof_or_error ->
        state.found
    end
  end

  # At the end of a piece, what is being taken so far is kept, and the
  # next piece is taken from its start.
  defp flush(chunk, %{capture: {key, start, parts}} = state),
    do: %{state | capture: {key, 0, [parts, slice(chunk, start, byte_size(chunk))]}}

  defp flush(_chunk, state), do: state

  defp slice(chunk, from, to), do: binary_part(chunk, from, to - from)

  defp scan(_chunk, _rest, _at, %{phase: :done} = state), do: state
  defp scan(_chunk, <<>>, _at, state), do: state

  defp scan(chunk, <<c, rest::binary>>, at, state),
    do: scan(chunk, rest, at + 1, step(c, chunk, at, state))

  @space ~c" \t\r\n"

  # Before the object.
  defp step(?{, _chunk, _at, %{phase: :start} = state), do: %{state | phase: :key, depth: 1}
  defp step(c, _chunk, _at, %{phase: :start} = state) when c in @space, do: state
  defp step(_c, _chunk, _at, %{phase: :start} = state), do: %{state | phase: :done}

  # Waiting for a key, or for the end of the object.
  defp step(?", _chunk, _at, %{phase: :key} = state),
    do: %{state | phase: :in_key, key: [], key_size: 0}

  defp step(?}, _chunk, _at, %{phase: :key} = state), do: %{state | phase: :done}
  defp step(_c, _chunk, _at, %{phase: :key} = state), do: state

  # A key's text. Keys asked for have no escapes, so an escaped
  # character only has to be passed over.
  defp step(c, _chunk, _at, %{phase: :in_key, escape: true} = state),
    do: %{state | escape: false} |> add_key(c)

  defp step(?\\, _chunk, _at, %{phase: :in_key} = state), do: %{state | escape: true}
  defp step(?", _chunk, _at, %{phase: :in_key} = state), do: %{state | phase: :colon}
  defp step(c, _chunk, _at, %{phase: :in_key} = state), do: add_key(state, c)

  defp step(?:, _chunk, _at, %{phase: :colon} = state), do: %{state | phase: :value_start}
  defp step(_c, _chunk, _at, %{phase: :colon} = state), do: state

  defp step(c, _chunk, _at, %{phase: :value_start} = state) when c in @space, do: state

  defp step(c, chunk, at, %{phase: :value_start} = state) do
    key = state.key |> Enum.reverse() |> IO.iodata_to_binary()

    capture =
      if state.key_size <= 256 and MapSet.member?(state.wanted, key),
        do: {key, at, []}

    step(c, chunk, at, %{state | phase: :value, capture: capture, size: 0})
  end

  # A value: it ends at a comma or the object's brace outside any string
  # and at the object's own depth.
  defp step(c, _chunk, _at, %{phase: :value, string: true, escape: true} = state),
    do: grow(%{state | escape: false}, c)

  defp step(?\\, _chunk, _at, %{phase: :value, string: true} = state),
    do: grow(%{state | escape: true}, ?\\)

  defp step(?", _chunk, _at, %{phase: :value, string: true} = state),
    do: grow(%{state | string: false}, ?")

  defp step(c, _chunk, _at, %{phase: :value, string: true} = state), do: grow(state, c)

  defp step(c, chunk, at, %{phase: :value, depth: 1} = state) when c in [?,, ?}] do
    state = finish(chunk, at, state)

    cond do
      state.phase == :done or c == ?} -> %{state | phase: :done}
      true -> %{state | phase: :key}
    end
  end

  defp step(?", _chunk, _at, %{phase: :value} = state), do: grow(%{state | string: true}, ?")

  defp step(c, _chunk, _at, %{phase: :value} = state) when c in [?{, ?[],
    do: grow(%{state | depth: state.depth + 1}, c)

  defp step(c, _chunk, _at, %{phase: :value} = state) when c in [?}, ?]],
    do: grow(%{state | depth: state.depth - 1}, c)

  defp step(c, _chunk, _at, %{phase: :value} = state), do: grow(state, c)

  defp add_key(state, c) do
    if state.key_size < 257,
      do: %{state | key: [c | state.key], key_size: state.key_size + 1},
      else: state
  end

  # Counts what is being taken, and drops it when it grows too long.
  defp grow(%{capture: nil} = state, _c), do: state

  defp grow(state, _c) do
    if state.size >= state.max,
      do: %{state | capture: nil},
      else: %{state | size: state.size + 1}
  end

  defp finish(_chunk, _at, %{capture: nil} = state), do: state

  defp finish(chunk, at, %{capture: {key, start, parts}} = state) do
    text = IO.iodata_to_binary([parts, slice(chunk, start, at)]) |> String.trim()
    found = Map.put(state.found, key, text)
    phase = if map_size(found) == MapSet.size(state.wanted), do: :done, else: state.phase
    %{state | found: found, capture: nil, phase: phase}
  end
end
