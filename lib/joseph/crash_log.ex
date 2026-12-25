defmodule Joseph.CrashLog do
  @moduledoc """
  Takes the data out of crash reports before they are logged.

  When a process crashes, OTP and Elixir log the last message it was sent,
  its state and the reason, and the reason of a call that timed out holds
  the whole message of the call. In this server those can be a session's
  token, an `Authorization` header or the text of a request. A web server
  that catches an exception logs its message, which may quote the request.

  This primary `:logger` filter runs before Elixir's translator puts such
  a report into words, and writes the words itself: what crashed, the kind
  of failure (`Joseph.Failure`) and the stacktrace, with the number of
  arguments in place of the arguments. It rewrites:

    * the reports of a `GenServer`, a `gen_statem`, a `gen_event`, a task,
      a supervisor and any `proc_lib` process that crashes;
    * the report of a message a `GenServer` had no clause for, and a
      supervisor's of a message it did not expect;
    * telemetry's report of a handler it has detached because it failed,
      which quotes the error and the arguments of the call that failed:
      Phoenix's and LiveView's handlers are given the request;
    * the emulator's report of a plain process that crashes;
    * any other event with a `crash_reason` in its metadata, which is how
      Bandit and DBConnection mark theirs.

  A line the code writes with `Logger` is not changed, so such a line must
  describe a caught error with `Joseph.Failure.describe/3` and never with
  `inspect/1` or `Exception.message/1`.

  The filter never raises, since `:logger` removes one that does. An event
  it fails on is logged as a fixed line.

  Development keeps the full reports (`config :joseph, Joseph.CrashLog,
  full: true`).
  """

  alias Joseph.Failure

  @id :joseph_crash_log
  @withheld "[A crash report was withheld: its data could not be taken out]"

  @doc "Starts filtering, unless the configuration asks for full reports."
  def install do
    :logger.remove_primary_filter(@id)

    unless Application.get_env(:joseph, __MODULE__, [])[:full] do
      :ok = :logger.add_primary_filter(@id, {&__MODULE__.filter/2, []})
    end

    :ok
  end

  @doc false
  def filter(%{msg: msg, meta: meta} = event, _config) do
    case words(msg, meta) do
      nil -> :ignore
      text -> %{event | msg: {:string, text}, meta: Map.delete(meta, :crash_reason)}
    end
  catch
    _kind, _reason ->
      %{event | msg: {:string, @withheld}, meta: Map.delete(meta, :crash_reason)}
  end

  def filter(_event, _config), do: :ignore

  defp words({:report, %{label: {:gen_server, :terminate}} = report}, _meta),
    do: ["GenServer ", inspect(report.name), " terminating" | crash(report.reason)]

  defp words({:report, %{label: {:gen_statem, :terminate}} = report}, _meta) do
    {_kind, reason, stacktrace} = report.reason
    [":gen_statem ", inspect(report.name), " terminating" | crash({reason, stacktrace})]
  end

  defp words({:report, %{label: {:gen_event, :terminate}} = report}, _meta) do
    reason = with {:EXIT, why} <- report.reason, do: why

    [":gen_event handler ", handler(report.handler), " of ", inspect(report.name)] ++
      [" terminating" | crash(reason)]
  end

  defp words({:report, %{label: {:proc_lib, :crash}, report: [crashed | _linked]}}, _meta) do
    {_kind, reason, stacktrace} = crashed[:error_info]
    ["Process ", inspect(crashed[:pid]), " terminating" | crash({reason, stacktrace})]
  end

  defp words({:report, %{label: {:supervisor, :progress}}}, _meta), do: nil

  defp words({:report, %{label: {:supervisor, context}, report: report}}, _meta) do
    child = report[:offender] || []
    name = child[:id] || child[:pid]

    ["Child ", if(is_atom(name) or is_pid(name), do: inspect(name), else: "of a supervisor")] ++
      [" (", inspect(context), ")" | crash(report[:reason])]
  end

  defp words({:report, %{label: {:application_controller, :exit}, report: report}}, _meta) do
    # An application's exit has the reason inside `{reason, {module, :start, args}}`
    # when it could not start. `Joseph.Failure.name/1` names the child that
    # failed and why.
    ["Application ", inspect(report[:application]), " exited" | crash(report[:exited])]
  end

  defp words({:report, %{label: {Task.Supervisor, :terminating}, report: report}}, _meta) do
    ["Task ", inspect(report.name), " terminating" | crash(report.reason)] ++
      ["\nFunction: ", inspect(report.function)]
  end

  # `:gen_server` has the report's fields beside the label, and `GenServer`
  # one level down.
  defp words({:report, %{label: {_behaviour, :no_handle_info}} = report}, _meta) do
    module = Map.get(report, :module) || report.report.module
    "#{inspect(module)} received a message it has no clause for in handle_info/2"
  end

  defp words({:report, %{label: {DynamicSupervisor, :unexpected_msg}}}, meta),
    do: unexpected("DynamicSupervisor", meta)

  # Telemetry's. A handler's name can hold a reference or a process, and
  # says which one it was.
  defp words(
         {:report, %{handler_id: id, kind: kind, reason: reason, stacktrace: stacktrace}},
         _meta
       ) do
    {what, lines} = Failure.crash({reason, stacktrace})
    what = if kind == :error, do: what, else: Failure.describe(kind, reason)

    ["Telemetry handler ", handler_name(id), " has failed and has been detached\n** ", what] ++
      for(line <- lines, do: ["\n    ", line])
  end

  defp words({:report, _report}, %{crash_reason: reason}), do: caught(reason)

  # From the emulator: a process with no `proc_lib` around it.
  defp words({~c"Error in process " ++ _, [pid | rest]}, _meta),
    do: ["Process ", inspect(pid), " terminating" | crash(List.last(rest))]

  defp words({~c"** Generic server " ++ _, [name, _last, _state, reason | _]}, _meta),
    do: ["GenServer ", inspect(name), " terminating" | crash(reason)]

  defp words({~c"Supervisor received unexpected message" ++ _, _args}, meta),
    do: unexpected("Supervisor", meta)

  defp words(_msg, %{crash_reason: reason}), do: caught(reason)
  defp words(_msg, _meta), do: nil

  # The filter runs in the process that logs, which is the supervisor.
  defp unexpected(kind, meta) do
    name =
      case is_pid(meta[:pid]) and Process.info(meta.pid, :registered_name) do
        {:registered_name, name} when is_atom(name) -> name
        _ -> meta[:pid]
      end

    "#{kind} #{inspect(name)} received a message it did not expect"
  end

  # Most are strings or tuples of modules and strings that the code chose.
  # Anything else in one is left out.
  defp handler_name(id) when is_binary(id) or is_atom(id), do: inspect(id)
  defp handler_name(id) when is_tuple(id), do: inspect(elem(id, 0), limit: 1, printable_limit: 80)
  defp handler_name(_id), do: "with no plain name"

  defp caught(reason), do: ["An error was caught" | crash(reason)]

  defp crash(reason) do
    {what, stacktrace} = Failure.crash(reason)
    ["\n** ", what | for(line <- stacktrace, do: ["\n    ", line])]
  end

  defp handler({module, _id}), do: inspect(module)
  defp handler(module), do: inspect(module)
end
