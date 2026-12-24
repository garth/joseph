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
    * the report of a message a `GenServer` had no clause for;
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
    # when it could not start.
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

  defp words({:report, _report}, %{crash_reason: reason}), do: caught(reason)

  # From the emulator: a process with no `proc_lib` around it.
  defp words({~c"Error in process " ++ _, [pid | rest]}, _meta),
    do: ["Process ", inspect(pid), " terminating" | crash(List.last(rest))]

  defp words({~c"** Generic server " ++ _, [name, _last, _state, reason | _]}, _meta),
    do: ["GenServer ", inspect(name), " terminating" | crash(reason)]

  defp words(_msg, %{crash_reason: reason}), do: caught(reason)
  defp words(_msg, _meta), do: nil

  defp caught(reason), do: ["An error was caught" | crash(reason)]

  defp crash(reason) do
    {what, stacktrace} = Failure.crash(reason)
    ["\n** ", what | for(line <- stacktrace, do: ["\n    ", line])]
  end

  defp handler({module, _id}), do: inspect(module)
  defp handler(module), do: inspect(module)
end
