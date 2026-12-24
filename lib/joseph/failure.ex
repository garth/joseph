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

  @doc "Whether an exit is a call that got no answer in time."
  def timeout?(:exit, {:timeout, {_module, _function, args}}) when is_list(args), do: true
  def timeout?(_kind, _reason), do: false

  defp what(:error, %module{} = exception) when is_exception(exception),
    do: "raised #{inspect(module)}"

  defp what(:error, reason), do: "raised #{name(reason)}"
  defp what(:throw, _value), do: "threw a value"

  defp what(:exit, {:timeout, {module, function, args}}) when is_list(args),
    do: "a call to #{mfa(module, function, args)} timed out"

  defp what(:exit, {reason, {module, function, args}}) when is_list(args),
    do: "a call to #{mfa(module, function, args)} exited (#{name(reason)})"

  defp what(:exit, reason), do: "exited (#{name(reason)})"

  # The name of a reason, without what it carries.
  defp name(%module{}), do: inspect(module)
  defp name(reason) when is_atom(reason), do: inspect(reason)

  defp name({%module{}, stacktrace}) when is_list(stacktrace), do: inspect(module)

  defp name(reason) when is_tuple(reason) and tuple_size(reason) > 0 do
    case elem(reason, 0) do
      tag when is_atom(tag) -> inspect(tag)
      _other -> "unnamed"
    end
  end

  defp name(_reason), do: "unnamed"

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
