defmodule Joseph.FailureTest do
  use ExUnit.Case, async: true

  alias Joseph.Failure

  @secret "a token no log may hold"

  defp caught(fun) do
    fun.()
    flunk("nothing was raised")
  catch
    kind, reason -> {Failure.describe(kind, reason, __STACKTRACE__), kind, reason}
  end

  test "an exit from a call says what it called and why, without the message" do
    {:ok, pid} = Agent.start(fn -> nil end)
    :sys.suspend(pid)
    {text, kind, reason} = caught(fn -> GenServer.call(pid, {:line, @secret}, 10) end)

    refute text =~ @secret
    assert text =~ "GenServer.call"
    assert Failure.timeout?(kind, reason)
  end

  test "an exception is named by its module alone" do
    {text, kind, reason} = caught(fn -> raise ArgumentError, "bad line: " <> @secret end)

    refute text =~ @secret
    assert text =~ "ArgumentError"
    refute Failure.timeout?(kind, reason)
  end

  test "a thrown term and an unknown exit are not quoted" do
    for fun <- [fn -> throw({:bad, @secret}) end, fn -> exit({:odd, %{line: @secret}}) end] do
      {text, _kind, _reason} = caught(fun)
      refute text =~ @secret
      assert is_binary(text) and text != ""
    end
  end

  test "the arguments kept in a stacktrace are not quoted" do
    {text, _kind, _reason} = caught(fn -> apply(String, :to_integer, [@secret]) end)
    refute text =~ @secret
  end

  describe "crash/1" do
    test "gives the words and the stacktrace of a crashed process, with no arguments" do
      stacktrace = [{String, :to_integer, [@secret], [file: ~c"lib/string.ex", line: 7]}]

      assert {"raised FunctionClauseError", [line]} =
               Failure.crash({%FunctionClauseError{module: String}, stacktrace})

      assert line =~ "String.to_integer/1"
      assert line =~ "lib/string.ex:7"
    end

    test "reads an Erlang error, a call's exit and a bare reason" do
      stacktrace = [{Worker, :run, 1, []}]
      assert {text, [_line]} = Failure.crash({{:badmatch, @secret}, stacktrace})
      assert text == "raised :badmatch"

      call = {:timeout, {GenServer, :call, [self(), @secret, 10]}}
      assert Failure.crash(call) == {"a call to GenServer.call/3 timed out", []}
      assert {"a call to GenServer.call/3 timed out", [_]} = Failure.crash({call, stacktrace})
      assert Failure.crash(:killed) == {"exited (:killed)", []}
      assert Failure.crash({:shutdown, @secret}) == {"exited (:shutdown)", []}
    end
  end

  test "name/1 gives atoms, numbers, modules and tags, and nothing they hold" do
    assert Failure.name(:enoent) == ":enoent"
    assert Failure.name({:status, 502}) == "{:status, 502}"
    assert Failure.name({:bad, @secret}) == ":bad"
    assert Failure.name(%File.Error{reason: :eacces, path: @secret}) == "File.Error (:eacces)"
    assert Failure.name(@secret) == "unnamed"
    assert Failure.name(%{line: @secret}) == "unnamed"
    assert Failure.name({@secret, 1}) == "unnamed"
  end

  test "name/1 keeps the atoms and numbers beside a tag" do
    assert Failure.name({:copilot_config, @secret, :changed}) == "{:copilot_config, …, :changed}"
    assert Failure.name({:http_error, 502, @secret}) == "{:http_error, 502, …}"

    assert Failure.name({:badarg, [{:erlang, :hd, [@secret], [file: ~c"x"]}]}) == ":badarg"
  end

  test "name/1 says which child did not start, and why" do
    socket = {:mcp_socket, "/a/" <> @secret, :enoent}

    failed =
      {:shutdown,
       {:failed_to_start_child, Joseph.MCP.Server,
        {:shutdown, {:failed_to_start_child, Joseph.MCP.Listener, socket}}}}

    assert Failure.name(failed) ==
             ":shutdown: Joseph.MCP.Server did not start: " <>
               "Joseph.MCP.Listener did not start: {:mcp_socket, …, :enoent}"

    raised = {%RuntimeError{message: @secret}, [{Worker, :init, 1, []}]}
    failed = {:failed_to_start_child, {Worker, @secret}, {:EXIT, raised}}
    assert Failure.name(failed) == "Worker did not start: RuntimeError"
  end

  test "a refused subscription is logged without what the broker's client gave" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        reason = {:access_denied, @secret}
        Joseph.Subscriptions.Handler.subscription({:error, reason}, "home/ups", %{})
      end)

    assert log =~ "refused the subscription to home/ups: :access_denied"
    refute log =~ @secret
  end

  # The words for a caught error in a line of the log come from
  # Joseph.Failure. What this finds is the plain mistake, a reason printed
  # whole, in any call of Logger's.
  test "no line of the log prints a caught error whole" do
    found =
      for file <- Path.wildcard("lib/**/*.ex"),
          {_, printed} =
            file |> File.read!() |> Code.string_to_quoted!() |> Macro.prewalk([], &logged/2),
          line <- printed,
          do: "#{file}:#{line}"

    assert found == []
  end

  defp logged({{:., _, [{:__aliases__, _, [:Logger]}, _]}, _, args} = call, found) do
    {_, lines} = Macro.prewalk(args, [], &printed/2)
    {call, lines ++ found}
  end

  defp logged(node, found), do: {node, found}

  @caught [:reason, :error, :exception, :other]

  defp printed({:inspect, meta, [{name, _, context} | _]} = node, lines)
       when name in @caught and is_atom(context),
       do: {node, [meta[:line] | lines]}

  defp printed({{:., meta, [{:__aliases__, _, [:Exception]}, _]}, _, _} = node, lines),
    do: {node, [meta[:line] | lines]}

  defp printed(node, lines), do: {node, lines}

  test "SQLite's own words are kept, unless they quote the query" do
    assert Failure.name(%Exqlite.Error{message: "database is locked"}) =~ "database is locked"
    refute Failure.name(%Exqlite.Error{message: ~s(near "#{@secret}": syntax error)}) =~ @secret
  end
end
