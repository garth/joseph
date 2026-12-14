defmodule Joseph.Secrets.Json do
  @moduledoc """
  Masking a text that is one whole JSON document, an object or an array,
  as a task's report is. It is decoded with Jason, keeping the order of
  members, and walked:

    * the value of a member whose name is a secret's name
      (`Joseph.Secrets.Scanner.secret_name?/1`) is replaced whole,
      whatever it holds, unless it is an empty string, `null`, `true`,
      `false`, `[]`, `{}` or already a marker; an Authorization header's
      keeps the scheme it begins with, if it is one the rules know;
    * in an object whose `name` or `key` is a secret's name, so is the
      member `value` (`{"name": "DB_PASSWORD", "value": "..."}`);
    * a string under a cookie's or a session's name (`{"session": "..."}`,
      `Joseph.Secrets.Scanner.string_secret_name?/1`) is replaced;
    * in an array, the string after a long option that takes a secret is
      replaced (`["--token", "..."]`), as an argument list;
    * every other string, member names included, is masked as a text of
      its own, which decodes a string that is itself a JSON document, up
      to the scanner's limit of levels.

  The document is encoded again only if something changed, pretty if it
  was printed pretty; otherwise the text is kept as it was, byte for byte.
  Nothing here parses JSON by hand: a text Jason cannot decode is not a
  document, and the scanner reads it as text.
  """

  alias Joseph.Secrets.Scanner
  alias Jason.OrderedObject

  @marker "[redacted]"

  @doc "Whether `text` could be a JSON object or array: its first character that is not white space opens one."
  def document?(text) when is_binary(text) do
    case String.trim_leading(text) do
      "{" <> _ -> true
      "[" <> _ -> true
      _ -> false
    end
  end

  @doc """
  `{:ok, masked}` when `text` is a whole JSON document, with its strings
  masked at `level` (see `Joseph.Secrets.Scanner.scan/2`), or `:error`
  when it is not one.
  """
  def mask(text, level) do
    case Jason.decode(text, objects: :ordered_objects) do
      {:ok, value} when is_list(value) or is_struct(value, OrderedObject) ->
        case walk(value, level) do
          {_value, false} -> {:ok, text}
          {masked, true} -> {:ok, Jason.encode!(masked, pretty: pretty?(text))}
        end

      _ ->
        :error
    end
  end

  # Whether the document was printed with each member on a line of its
  # own: a newline and an indent straight after its first bracket. Only
  # then is it printed that way again, so that a compact document, deep
  # or not, does not grow by the indentation.
  defp pretty?(text), do: Regex.match?(~r/\A\s*[\[{][ \t]*\r?\n[ \t]+\S/, text)

  defp walk(%OrderedObject{values: members}, level) do
    paired? = pairs_secret?(members)

    {members, changed?} =
      Enum.map_reduce(members, false, fn {name, value}, changed? ->
        masked_name = Scanner.scan(name, level)

        {value, value_changed?} =
          cond do
            kept?(value) -> {value, false}
            Scanner.header_name?(name) -> {header(value), true}
            Scanner.secret_name?(name) -> {@marker, true}
            is_binary(value) and Scanner.string_secret_name?(name) -> {@marker, true}
            paired? and String.downcase(name) == "value" -> {@marker, true}
            true -> walk(value, level)
          end

        {{masked_name, value}, changed? or value_changed? or masked_name != name}
      end)

    {%OrderedObject{values: members}, changed?}
  end

  # An item after a long option that takes a secret (`--token`) is its
  # value.
  defp walk(list, level) when is_list(list) do
    {items, {changed?, _option?}} =
      Enum.map_reduce(list, {false, false}, fn item, {changed?, option?} ->
        {masked, item_changed?} =
          if option? and is_binary(item) and not kept?(item),
            do: {@marker, true},
            else: walk(item, level)

        {masked, {changed? or item_changed?, is_binary(item) and Scanner.secret_option?(item)}}
      end)

    {items, changed?}
  end

  defp walk(text, level) when is_binary(text) do
    masked = Scanner.scan(text, level)
    {masked, masked != text}
  end

  defp walk(other, _level), do: {other, false}

  # An Authorization header's value keeps a scheme it names, and loses
  # the rest.
  defp header(value) when is_binary(value) do
    case Scanner.scheme(value) do
      nil -> @marker
      scheme -> scheme <> " " <> @marker
    end
  end

  defp header(_value), do: @marker

  # Whether an object names a secret in its `name` or `key` member.
  defp pairs_secret?(members) do
    Enum.any?(members, fn {name, value} ->
      String.downcase(name) in ["name", "key"] and is_binary(value) and
        Scanner.secret_name?(value)
    end)
  end

  defp kept?(value) when value in ["", nil, true, false, [], @marker], do: true
  defp kept?(%OrderedObject{values: []}), do: true
  defp kept?(_value), do: false
end
