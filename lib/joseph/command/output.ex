defmodule Joseph.Command.Output do
  @moduledoc """
  What `Joseph.Command.run/3` keeps of a program's output: a binary of at
  most `limit` bytes. Past the limit it throws `{__MODULE__, kept}`, with
  the bytes up to the limit, which ends the read so that the caller can
  stop the program.
  """

  defstruct limit: 0, size: 0, parts: []

  @type t :: %__MODULE__{limit: pos_integer(), size: non_neg_integer(), parts: iodata()}

  @doc "A collector that keeps at most `limit` bytes."
  @spec new(pos_integer()) :: t()
  def new(limit) when is_integer(limit) and limit > 0, do: %__MODULE__{limit: limit}

  @doc false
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
