defmodule Joseph.Harness.Codex.Config do
  @moduledoc """
  Writes Codex configuration as `-c key=value` arguments.

  Codex reads each value as TOML, so a value is written as a TOML value:
  a string as a basic string with its escapes, a list as an array and a
  map as an inline table. A key is a dotted path whose parts are quoted
  when they are not bare TOML keys, as a folder's path is.
  """

  @doc """
  The `-c` arguments for `settings`, a list of `{key, value}` where `key`
  is a list of key parts or one bare dotted key.
  """
  def args(settings) when is_list(settings) do
    Enum.flat_map(settings, fn {key, value} -> ["-c", "#{key(key)}=#{value(value)}"] end)
  end

  @doc "A dotted TOML key from its parts."
  def key(parts) when is_list(parts), do: Enum.map_join(parts, ".", &part/1)
  def key(key) when is_binary(key), do: key

  defp part(part) when is_atom(part), do: part(Atom.to_string(part))

  defp part(part) when is_binary(part) do
    if part =~ ~r/\A[A-Za-z0-9_-]+\z/, do: part, else: string(part)
  end

  @doc "A TOML value."
  def value(value) when is_binary(value), do: string(value)
  def value(value) when is_boolean(value), do: to_string(value)
  def value(value) when is_integer(value), do: Integer.to_string(value)
  def value(value) when is_atom(value), do: string(Atom.to_string(value))
  def value(list) when is_list(list), do: "[" <> Enum.map_join(list, ", ", &value/1) <> "]"

  def value(%{} = map) do
    pairs =
      map
      |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
      |> Enum.map_join(", ", fn {key, value} -> "#{part(key)} = #{value(value)}" end)

    "{" <> pairs <> "}"
  end

  # A TOML basic string. JSON's escapes are TOML's, except that JSON may
  # write `\/`, which Jason does not, so a JSON string is a TOML one.
  defp string(text), do: Jason.encode!(text)
end
