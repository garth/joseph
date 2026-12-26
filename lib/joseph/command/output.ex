defmodule Joseph.Command.Output do
  @moduledoc """
  What `Joseph.Command.run/3` keeps of a program's output: a binary of at
  most `limit` bytes. Past the limit it throws `{__MODULE__, kept}`, with
  the bytes up to the limit, which ends the read so that the caller can
  stop the program.

  Given `{pid, ref}` as `:header`, it takes the first line of the output
  for a process ID, sends `{ref, id}` to `pid` and keeps the rest:
  `Joseph.Command`'s wrapper writes the ID of the process group there.
  """

  defstruct limit: 0, size: 0, parts: [], header: nil, pending: ""

  @type t :: %__MODULE__{
          limit: pos_integer(),
          size: non_neg_integer(),
          parts: iodata(),
          header: {pid(), reference()} | nil,
          pending: binary()
        }

  # Longer than any process ID and its newline.
  @header_limit 24

  @doc "A collector that keeps at most `limit` bytes."
  @spec new(pos_integer(), keyword()) :: t()
  def new(limit, opts \\ []) when is_integer(limit) and limit > 0,
    do: %__MODULE__{limit: limit, header: Keyword.get(opts, :header)}

  @doc false
  def add(%__MODULE__{header: {pid, ref}, pending: pending} = output, data) do
    text = pending <> data

    case :binary.split(text, "\n") do
      [line, rest] ->
        case Integer.parse(line) do
          {id, ""} when id > 1 -> send(pid, {ref, id})
          _ -> :ok
        end

        add(%{output | header: nil, pending: ""}, rest)

      [_] when byte_size(text) < @header_limit ->
        %{output | pending: text}

      [_] ->
        add(%{output | header: nil, pending: ""}, text)
    end
  end

  def add(%__MODULE__{limit: limit, size: size, parts: parts} = output, data) do
    size = size + byte_size(data)

    if size > limit do
      kept = IO.iodata_to_binary([parts | data])
      throw({__MODULE__, binary_part(kept, 0, limit)})
    else
      %{output | size: size, parts: [parts | data]}
    end
  end
end

defimpl Collectable, for: Joseph.Command.Output do
  def into(output) do
    {output,
     fn
       output, {:cont, data} -> Joseph.Command.Output.add(output, data)
       output, :done -> IO.iodata_to_binary(output.parts)
       _output, :halt -> :ok
     end}
  end
end
