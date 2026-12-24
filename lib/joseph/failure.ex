defmodule Joseph.Failure do
  @moduledoc """
  An error, exit or throw in words that are safe to log.

  The usual texts quote what the code was working on: a call that timed
  out prints the message it sent, and a `KeyError` or a `MatchError` the
  term it was given. In this server that can be a session's token, an
  `Authorization` header or the text of a request. `describe/3` names the
  kind of failure and where it happened, and never a value.
  """

  @doc """
  Describes what a `catch kind, reason` caught, such as `a call to
  GenServer.call/3 timed out, at Joseph.Sessions.call/4
  (lib/joseph/sessions.ex:993)`.
  """
  def describe(kind, reason, stacktrace \\ []), do: what(kind, reason) <> at(stacktrace)

  @doc """
  Describes the reason a crashed process gives, which may have a stacktrace
  beside it. Returns the words and the lines of the stacktrace, with the
  number of arguments in place of the arguments.
  """
  def crash(reason) do
    case split(reason) do
      {{_reason, {_module, _function, args}} = exit, stacktrace} when is_list(args) ->
        {what(:exit, exit), lines(stacktrace)}

      {reason, []} ->
        {what(:exit, reason), []}

      {reason, stacktrace} ->
        {what(:error, reason), lines(stacktrace)}
    end
  end

  defp split({reason, [{_module, _function, _args, _location} | _] = stacktrace}),
    do: {reason, stacktrace}

  defp split(reason), do: {reason, []}

  defp lines(stacktrace) do
    for {module, function, args, location} <- stacktrace do
      arity = if is_list(args), do: length(args), else: args
      where = Keyword.take(location, [:file, :line])
      Exception.format_stacktrace_entry({module, function, arity, where})
    end
  end

  @doc "Whether an exit is a call that got no answer in time."
  def timeout?(:exit, {:timeout, {_module, _function, args}}) when is_list(args), do: true
  def timeout?(_kind, _reason), do: false

  defp what(:error, reason), do: "raised " <> name(reason)
  defp what(:throw, _value), do: "threw a value"

  defp what(:exit, {:timeout, {module, function, args}}) when is_list(args),
    do: "a call to #{mfa(module, function, args)} timed out"

  defp what(:exit, {reason, {module, function, args}}) when is_list(args),
    do: "a call to #{mfa(module, function, args)} exited (#{name(reason)})"

  defp what(:exit, reason), do: "exited (#{name(reason)})"

  # The messages of these two are about the database. One of SQLite's with a
  # quotation mark in it quotes the query. File and network errors have the
  # reason as an atom.
  defp detail(%module{message: message})
       when module in [Exqlite.Error, DBConnection.ConnectionError] and is_binary(message),
       do: if(message =~ ~r/["']/, do: "", else: " (#{message})")

  defp detail(%{reason: reason}) when is_atom(reason), do: " (#{inspect(reason)})"
  defp detail(_exception), do: ""

  @doc """
  The name of a reason, such as the one in `{:error, reason}`: an atom, a
  number, the module of a struct, or a tuple that begins with an atom, with
  its atoms and numbers and `…` in place of the rest: `{:copilot_config, …,
  :changed}`. When the rest holds none of either, the tag is given alone.

  A supervisor's reason for a child that did not start is followed down to
  the last child, since the outer reason says nothing about it: `:shutdown:
  Joseph.MCP.Server did not start: Joseph.MCP.Listener did not start:
  {:mcp_socket, …, :enoent}`.
  """
  def name(%module{} = exception) when is_exception(exception),
    do: inspect(module) <> detail(exception)

  def name(%module{}), do: inspect(module)
  def name(reason) when is_atom(reason) or is_number(reason), do: inspect(reason)

  def name({:shutdown, {:failed_to_start_child, _id, _reason} = failed}),
    do: ":shutdown: " <> name(failed)

  def name({:failed_to_start_child, id, reason}) do
    below =
      case reason do
        {:shutdown, {:failed_to_start_child, _, _} = deeper} -> name(deeper)
        {:EXIT, why} -> name(why)
        why -> name(why)
      end

    child(id) <> " did not start: " <> below
  end

  # A reason with its stacktrace.
  def name({reason, [{module, function, _args, location} | _]})
      when is_atom(module) and is_atom(function) and is_list(location),
      do: name(reason)

  def name(reason) when is_tuple(reason) and is_atom(elem(reason, 0)) do
    [tag | rest] = Tuple.to_list(reason)

    cond do
      Enum.all?(rest, &plain?/1) -> inspect(reason)
      Enum.any?(rest, &plain?/1) -> "{" <> Enum.map_join([tag | rest], ", ", &part/1) <> "}"
      true -> inspect(tag)
    end
  end

  def name(_reason), do: "unnamed"

  defp plain?(term), do: is_atom(term) or is_number(term)
  defp part(term), do: if(plain?(term), do: inspect(term), else: "…")

  defp child(id) when is_atom(id), do: inspect(id)
  defp child({module, _id}) when is_atom(module), do: inspect(module)
  defp child(_id), do: "a child"

  # The first frame of the server's own, or the first of all.
  defp at([]), do: ""

  defp at(stacktrace) do
    {module, function, arity, location} =
      Enum.find(stacktrace, hd(stacktrace), fn {module, _, _, _} ->
        String.starts_with?(Atom.to_string(module), "Elixir.Joseph")
      end)

    ", at " <> mfa(module, function, arity) <> where(location[:file], location[:line])
  end

  defp where(nil, _line), do: ""
  defp where(file, nil), do: " (#{file})"
  defp where(file, line), do: " (#{file}:#{line})"

  # A frame has its arguments in place of their number when no clause
  # matched them.
  defp mfa(module, function, args) when is_list(args), do: mfa(module, function, length(args))
  defp mfa(module, function, arity), do: Exception.format_mfa(module, function, arity)
end
