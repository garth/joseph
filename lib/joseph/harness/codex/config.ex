defmodule Joseph.Harness.Codex.Config do
  @moduledoc """
  Writes Codex configuration as `-c key=value` arguments.

  Codex reads each value as TOML, so a value is written as a TOML value:
  a string as a basic string with its escapes, a list as an array and a
  map as an inline table.

  A key is a dotted path of bare TOML keys. Codex 0.177 splits the key of
  a `-c` override at every dot and does not read TOML quotes, so
  `projects."/srv/repo".trust_level` sets a project named `"/srv/repo"`,
  quotes and all, and a path with a dot in it is cut in two. A key that is
  not a bare key, such as a folder's path, therefore goes inside the value,
  as a key of an inline table: `projects={"/srv/repo" = {...}}`. Codex
  merges a table given this way into the user's own configuration, key by
  key, so the rest of their `projects` table stays as it is.
  """

  @doc """
  The `-c` arguments for `settings`, a list of `{key, value}` where `key`
  is a list of key parts or one bare dotted key.
  """
  def args(settings) when is_list(settings) do
    Enum.flat_map(settings, fn {key, value} -> ["-c", "#{key(key)}=#{value(value)}"] end)
  end

  @doc """
  A dotted key from its parts, each of which must be a bare TOML key
  (see above). Anything else raises an `ArgumentError`.
  """
  def key(parts) when is_list(parts), do: Enum.map_join(parts, ".", &part/1)
  def key(key) when is_binary(key), do: key

  defp part(part) when is_atom(part), do: part(Atom.to_string(part))

  defp part(part) when is_binary(part) do
    if bare?(part),
      do: part,
      else: raise(ArgumentError, "Codex cannot read #{inspect(part)} in a -c key")
  end

  defp bare?(part), do: part =~ ~r/\A[A-Za-z0-9_-]+\z/

  # A key inside an inline table, where TOML's quotes are read.
  defp table_key(key) do
    key = to_string(key)
    if bare?(key), do: key, else: string(key)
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
      |> Enum.map_join(", ", fn {key, value} -> "#{table_key(key)} = #{value(value)}" end)

    "{" <> pairs <> "}"
  end

  # A TOML basic string. JSON's escapes are TOML's, except that JSON may
  # write `\/`, which Jason does not, so a JSON string is a TOML one.
  defp string(text), do: Jason.encode!(text)
end
