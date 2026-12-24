defmodule Joseph.Secrets.Members do
  @moduledoc """
  Reads the members that follow one in an object written as JSON, or as a
  map of Elixir, Ruby or JavaScript, inside a text that is no document,
  for `Joseph.Secrets.Scanner`: a name/value record may hold a list,
  another object or a string with quotes in it between its name and its
  value.

  The quotes may be escaped, as they are in JSON inside JSON: a string
  ends at a quote with as many backslashes before it as the one that
  opened it. The reading stops at the end of the object, at the first
  thing that is no member, and after 4,000 bytes.
  """

  @bytes 4_000

  # A comma and the next member's name, after what is left of the
  # backslashes of a line break.
  @member ~r/\G[\s\\]{0,400}+,[\s\\]{0,400}(?:["'`](?<quoted>[\w$.@-]{1,60})\\*["'`]|(?<bare>[\w$.@-]{1,60}))[ \t]*(?::|=>)\s*/

  @scalar ~r/\G[^\s"'`,{}\[\]()\\]{0,200}/

  alias Joseph.Secrets.{RuleSet, Scanner}

  @doc """
  The patterns this module runs, compiled for `Joseph.Secrets.RuleSet`: a
  pattern written in a module is compiled again at every run.
  """
  def patterns, do: %{member: Scanner.compiled(@member), scalar: Scanner.compiled(@scalar)}

  @doc """
  The members after the value that begins at the byte `at` of `text`, as
  `{key, at}` with the key in lower case and the byte its value begins
  at. It is a stream, so that a caller reads no further than it needs.
  """
  def following(text, at) do
    limit = at + @bytes
    re = RuleSet.get().members
    Stream.unfold(at, &member(text, &1, limit, re))
  end

  defp member(text, at, limit, re) do
    with finish when is_integer(finish) <- skip(text, at, limit, re),
         {:match, captures} <-
           :re.run(text, re.member, [{:offset, finish}, {:capture, :all, :index}]) do
      [{from, length} | names] = captures
      {name_at, name_length} = List.last(names)
      key = text |> binary_part(name_at, name_length) |> String.downcase()
      {{key, from + length}, from + length}
    else
      _ -> nil
    end
  end

  # The byte after the value that begins at `at`, or nil when it does not
  # end before `limit`.
  defp skip(text, at, limit, re) when at < limit and at < byte_size(text) do
    slashes = slashes(text, at, 0)

    case byte(text, at + slashes) do
      quote when quote in ~c("'`) ->
        string(text, at + slashes + 1, quote, slashes, limit)

      open when open in ~c({[%() ->
        nested(text, at + slashes, 0, limit)

      _ ->
        {:match, [{^at, length}]} =
          :re.run(text, re.scalar, [{:offset, at}, {:capture, :first, :index}])

        if length > 0, do: called(text, at + length, limit)
    end
  end

  defp skip(_text, _at, _limit, _re), do: nil

  # A call's arguments, or a struct's fields, after its name.
  defp called(text, at, limit) do
    if byte(text, at) in ~c({[(), do: nested(text, at, 0, limit), else: at
  end

  defp nested(text, at, _depth, limit) when at >= limit or at >= byte_size(text), do: nil

  defp nested(text, at, depth, limit) do
    case :binary.at(text, at) do
      open when open in ~c({[() ->
        nested(text, at + 1, depth + 1, limit)

      close when close in ~c(}]\)) ->
        if depth <= 1, do: at + 1, else: nested(text, at + 1, depth - 1, limit)

      char when char in ~c("\\) ->
        slashes = slashes(text, at, 0)

        if byte(text, at + slashes) == ?" do
          case string(text, at + slashes + 1, ?", slashes, limit) do
            nil -> nil
            finish -> nested(text, finish, depth, limit)
          end
        else
          nested(text, at + max(slashes, 1), depth, limit)
        end

      _ ->
        nested(text, at + 1, depth, limit)
    end
  end

  # The byte after the string that `slashes` backslashes and a quote
  # opened.
  defp string(text, at, _quote, _slashes, limit) when at >= limit or at >= byte_size(text),
    do: nil

  defp string(text, at, quote, slashes, limit) do
    case :binary.at(text, at) do
      ?\\ ->
        count = slashes(text, at, 0)

        if byte(text, at + count) == quote and closes?(count, slashes),
          do: at + count + 1,
          else: string(text, at + count + 1, quote, slashes, limit)

      ^quote when slashes == 0 ->
        at + 1

      _ ->
        string(text, at + 1, quote, slashes, limit)
    end
  end

  defp closes?(count, 0), do: rem(count, 2) == 0
  defp closes?(count, slashes), do: count == slashes

  defp slashes(_text, _at, 64), do: 64

  defp slashes(text, at, count) do
    if byte(text, at + count) == ?\\, do: slashes(text, at, count + 1), else: count
  end

  defp byte(text, at), do: if(at < byte_size(text), do: :binary.at(text, at))
end
