defmodule Joseph.PushAdapter do
  @moduledoc """
  A Req adapter for the push tests that sends nothing anywhere: it tells
  the test the request as it would have gone out, and answers 201.
  """

  def run(request) do
    # The send runs in a task the test started, which knows its callers.
    for pid <- Process.get(:"$callers", []), do: send(pid, {:requested, request})
    {request, Req.Response.new(status: 201)}
  end
end
