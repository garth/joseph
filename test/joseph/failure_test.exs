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
end
