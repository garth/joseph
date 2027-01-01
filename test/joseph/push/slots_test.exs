defmodule Joseph.Push.SlotsTest do
  use ExUnit.Case, async: true

  alias Joseph.Push.Slots

  setup do
    name = :"slots_#{System.unique_integer([:positive])}"
    start_supervised!({Slots, name: name, limit: 1})
    %{slots: name}
  end

  test "a send that runs out of time is stopped and its slot given back", %{slots: slots} do
    assert {:exit, :timeout} = Slots.run(fn -> Process.sleep(:infinity) end, 50, slots)
    assert {:ok, :done} = Slots.run(fn -> :done end, 50, slots)
    assert Slots.held(slots) == 0
  end

  test "the slot of a process that ends is free again, and so is its place in the queue",
       %{slots: slots} do
    test = self()

    holder =
      spawn(fn ->
        Slots.run(
          fn ->
            send(test, :holding)
            Process.sleep(:infinity)
          end,
          60_000,
          slots
        )
      end)

    assert_receive :holding
    waiter = spawn(fn -> Slots.run(fn -> send(test, :waiter_ran) end, 1_000, slots) end)
    Process.sleep(50)
    Process.exit(waiter, :kill)
    Process.exit(holder, :kill)

    assert {:ok, :next} = Slots.run(fn -> :next end, 1_000, slots)
    refute_received :waiter_ran
    assert Slots.held(slots) == 0
  end

  test "those that wait are let in one at a time, in turn", %{slots: slots} do
    test = self()

    for n <- 1..3 do
      spawn(fn ->
        Slots.run(
          fn ->
            send(test, {:ran, n})
            Process.sleep(30)
          end,
          1_000,
          slots
        )
      end)

      Process.sleep(10)
    end

    for n <- 1..3, do: assert_receive({:ran, ^n}, 1_000)
  end
end
