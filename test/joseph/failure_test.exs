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

  test "SQLite's own words are kept, unless they quote the query" do
    assert Failure.name(%Exqlite.Error{message: "database is locked"}) =~ "database is locked"
    refute Failure.name(%Exqlite.Error{message: ~s(near "#{@secret}": syntax error)}) =~ @secret
  end
end
