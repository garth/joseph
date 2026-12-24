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
  The name of a reason, such as the one in `{:error, reason}`: an atom, the
  module of a struct, or the tag of a tuple. A tuple of nothing but atoms and
  numbers is given whole. What anything else holds is left out.
  """
  def name(%module{} = exception) when is_exception(exception),
    do: inspect(module) <> detail(exception)

  def name(%module{}), do: inspect(module)
  def name(reason) when is_atom(reason) or is_number(reason), do: inspect(reason)

  def name({%module{}, stacktrace}) when is_list(stacktrace), do: inspect(module)

  def name(reason) when is_tuple(reason) and tuple_size(reason) > 0 do
    parts = Tuple.to_list(reason)

    cond do
      Enum.all?(parts, &(is_atom(&1) or is_number(&1))) -> inspect(reason)
      is_atom(hd(parts)) -> inspect(hd(parts))
      true -> "unnamed"
    end
  end

  def name(_reason), do: "unnamed"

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
