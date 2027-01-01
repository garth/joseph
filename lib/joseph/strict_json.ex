defmodule Joseph.StrictJson do
  @moduledoc """
  Reads JSON that a task can write and a harness reads after the server.

  An object may have one name twice, and readers differ in which member
  they take: Jason decodes to a map with the first, JavaScript takes the
  last, and Codex refuses the file. So the server could check one value and the
  harness use another. Text with a name twice in one object, at any depth,
  is an error here.
  """

  alias Jason.OrderedObject

  @doc """
  Decodes `text` as `Jason.decode/2` does, with `opts` passed on to it:
  `{:ok, value}`, `{:error, :repeated_name}` when an object in it has a name
  twice, or `{:error, :not_json}`.
  """
  def decode(text, opts \\ []) do
    with {:ok, value} <- Jason.decode(text, Keyword.put(opts, :objects, :ordered_objects)) do
      cond do
        repeated?(value) -> {:error, :repeated_name}
        opts[:objects] == :ordered_objects -> {:ok, value}
        true -> Jason.decode(text, opts)
      end
    else
      {:error, _reason} -> {:error, :not_json}
    end
  end

  defp repeated?(%OrderedObject{values: members}) do
    names = MapSet.new(members, fn {name, _value} -> name end)

    MapSet.size(names) != length(members) or
      Enum.any?(members, fn {_name, value} -> repeated?(value) end)
  end

  defp repeated?(list) when is_list(list), do: Enum.any?(list, &repeated?/1)
  defp repeated?(_value), do: false
end
