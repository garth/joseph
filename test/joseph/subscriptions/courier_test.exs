defmodule Joseph.Subscriptions.CourierTest do
  # The courier reads and marks subscription_sent from its own process.
  use Joseph.DataCase

  import ExUnit.CaptureLog

  alias Joseph.Repo
  alias Joseph.Subscriptions.{Courier, Sent}

  @t0 ~U[2026-12-19 12:00:00Z]
  @topic "home/storage/alerts/ups"

  defp record(state, seconds) do
    note = %{group: "power", state: state, title: "UPS #{state}", body: ""}

    {:ok, sent} =
      Sent.record("ups", @topic, note, "subscription/ups/x/power", DateTime.add(@t0, seconds))

    sent
  end

  defp start(send, opts \\ []) do
    start_supervised!({Courier, [name: nil, send: send] ++ opts})
  end

  test "gives the browsers what was sent, oldest first, and marks it" do
    record("onbatt", 0)
    record("online", 60)
    test = self()
    start(&send(test, {:pushed, &1.title}))

    assert_receive {:pushed, "UPS onbatt"}
    assert_receive {:pushed, "UPS online"}
    Process.sleep(50)
    assert Repo.all(from s in Sent, where: is_nil(s.browsers_at)) == []
  end

  test "is woken for what comes later, and gives each once" do
    test = self()
    courier = start(&send(test, {:pushed, &1.title}))
    refute_receive {:pushed, _}, 50

    record("onbatt", 0)
    Courier.wake(courier)
    assert_receive {:pushed, "UPS onbatt"}
    Courier.wake(courier)
    refute_receive {:pushed, _}, 50
  end

  test "after a failure it tries again, from the row that failed" do
    record("onbatt", 0)
    record("online", 60)
    test = self()
    {:ok, flag} = Agent.start_link(fn -> :fail end)

    send = fn note ->
      if Agent.get(flag, & &1) == :fail, do: raise("the database is gone")
      send(test, {:pushed, note.title})
    end

    log =
      capture_log(fn ->
        start(send, retry_after: 50)
        Process.sleep(30)
        Agent.update(flag, fn _ -> :ok end)
        assert_receive {:pushed, "UPS onbatt"}, 500
        assert_receive {:pushed, "UPS online"}, 500
      end)

    assert log =~ "could not give the browsers a notification"
  end
end
