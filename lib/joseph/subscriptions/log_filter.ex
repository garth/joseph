defmodule Joseph.Subscriptions.LogFilter do
  @moduledoc """
  Keeps the MQTT password out of the log. `tortoise311` holds the
  password in its connection's state, and a process that crashes has
  its state written to the log, so while the server is connected this
  primary `:logger` filter looks for the password in every log event
  that reaches it, at every level, and writes `[MQTT password]` in its
  place.

  It looks in three places:

    * a plain message, as text, for the password as written and as
      `inspect/1`, Erlang's `~p` and JSON escape it (without their
      quotes), since a message may hold a term someone printed;
    * a report, such as the crash report of a `GenServer`, inside the
      term, before Elixir's translator prints it: each binary, and each
      list of characters, that holds the password in any of those forms
      has it replaced, so that the report keeps its shape and is still
      translated as usual;
    * a message given as a format and its arguments, inside the
      arguments in the same way.

  A term printed into text by other means can still escape it: Erlang's
  `~p`, for one, splits a long string over lines. So the password is
  never put in a message on purpose, and this filter is the guard
  behind that.

  The filter never raises, since `:logger` removes a filter that does.
  An event it cannot check, such as text that is not valid Unicode, is
  logged as a fixed line saying it was withheld.

  The primary log level is checked before any primary filter, so events
  below it cost nothing here.
  """

  @id :joseph_mqtt_password
  @mask "[MQTT password]"
  @withheld "[A log event was withheld: the MQTT password filter could not check it]"

  @doc "Starts hiding `password`. A second call replaces the first."
  def hide(password) when is_binary(password) and password != "" do
    # Only the compiled pattern is kept, which prints as a reference: the
    # filter's configuration can be read by anyone who asks `:logger`.
    config = %{pattern: :binary.compile_pattern(forms(password))}
    :logger.remove_primary_filter(@id)
    :ok = :logger.add_primary_filter(@id, {&__MODULE__.filter/2, config})
  end

  def hide(_password), do: :ok

  @doc "Stops hiding the password (tests)."
  def forget do
    :logger.remove_primary_filter(@id)
    :ok
  end

  @doc """
  The forms the password may take in text: as written, and as
  `inspect/1`, Erlang's `~p` and JSON print it, without their quotes.
  """
  def forms(password) do
    [
      password,
      unquote_text(inspect(password, printable_limit: :infinity)),
      unquote_text(IO.chardata_to_string(:io_lib.format(~c"~p", [password]))),
      unquote_text(Jason.encode!(password))
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  rescue
    # Jason refuses bytes that are not UTF-8.
    _ ->
      [password, unquote_text(inspect(password, printable_limit: :infinity))] |> Enum.uniq()
  end

  defp unquote_text("<<\"" <> rest),
    do: rest |> String.replace_suffix("\">>", "") |> unquote_utf8()

  defp unquote_text("\"" <> rest), do: String.replace_suffix(rest, "\"", "")
  defp unquote_text(text), do: text

  defp unquote_utf8(text), do: String.replace_suffix(text, "\"/utf8>>", "")

  @doc false
  def filter(%{msg: msg} = event, config) do
    case scrub_msg(msg, config) do
      :unchanged -> :ignore
      {:changed, msg} -> %{event | msg: msg}
    end
  catch
    _kind, _reason -> withhold(event)
  end

  def filter(_event, _config), do: :ignore

  defp withhold(%{} = event), do: %{event | msg: {:string, @withheld}}

  defp scrub_msg({:string, chardata}, config) do
    text = text(chardata)

    if :binary.match(text, config.pattern) == :nomatch,
      do: :unchanged,
      else: {:changed, {:string, mask(text, config)}}
  end

  defp scrub_msg({:report, report}, config) do
    if holds?(report, config),
      do: {:changed, {:report, scrub(report, config)}},
      else: :unchanged
  end

  defp scrub_msg({format, args}, config) when is_list(args) do
    if holds?(format, config) or holds?(args, config),
      do: {:changed, {scrub(format, config), scrub(args, config)}},
      else: :unchanged
  end

  defp scrub_msg(_msg, _config), do: :unchanged

  # Chardata as a binary. Anything that is not valid raises, and the
  # event is withheld.
  defp text(text) when is_binary(text), do: text

  defp text(chardata) do
    case :unicode.characters_to_binary(chardata) do
      text when is_binary(text) -> text
      _ -> IO.iodata_to_binary(chardata)
    end
  end

  defp mask(text, config), do: :binary.replace(text, config.pattern, @mask, [:global])

  # Whether the password is anywhere in `term`. Nothing is built, so a
  # large term that does not hold it costs only the walk.
  defp holds?(term, config) when is_binary(term),
    do: :binary.match(term, config.pattern) != :nomatch

  defp holds?(term, config) when is_list(term) do
    case characters(term) do
      {:ok, text} -> holds?(text, config)
      :error -> list_holds?(term, config)
    end
  end

  defp holds?(term, config) when is_tuple(term),
    do: term |> Tuple.to_list() |> list_holds?(config)

  # A struct is a map, but not always an enumerable one.
  defp holds?(term, config) when is_map(term),
    do: term |> :maps.to_list() |> list_holds?(config)

  defp holds?(_term, _config), do: false

  defp list_holds?([], _config), do: false
  defp list_holds?([head | tail], config), do: holds?(head, config) or list_holds?(tail, config)
  defp list_holds?(tail, config), do: holds?(tail, config)

  # `term` with the password replaced wherever it is.
  defp scrub(term, config) when is_binary(term) do
    if holds?(term, config), do: mask(term, config), else: term
  end

  defp scrub(term, config) when is_list(term) do
    case characters(term) do
      {:ok, text} ->
        if holds?(text, config), do: String.to_charlist(mask(text, config)), else: term

      :error ->
        scrub_list(term, config)
    end
  end

  defp scrub(term, config) when is_tuple(term),
    do: term |> Tuple.to_list() |> scrub_list(config) |> List.to_tuple()

  defp scrub(term, config) when is_map(term),
    do: term |> :maps.to_list() |> scrub_list(config) |> :maps.from_list()

  defp scrub(term, _config), do: term

  defp scrub_list([], _config), do: []
  defp scrub_list([head | tail], config), do: [scrub(head, config) | scrub_list(tail, config)]
  defp scrub_list(tail, config), do: scrub(tail, config)

  # A list of characters as text, or `:error` for any other list.
  defp characters([]), do: :error

  defp characters(list) do
    if chars?(list) do
      case :unicode.characters_to_binary(list) do
        text when is_binary(text) -> {:ok, text}
        _ -> :error
      end
    else
      :error
    end
  end

  defp chars?([]), do: true
  defp chars?([c | rest]) when is_integer(c) and c >= 0 and c <= 0x10FFFF, do: chars?(rest)
  defp chars?(_), do: false
end
