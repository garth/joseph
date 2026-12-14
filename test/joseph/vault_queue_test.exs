defmodule Joseph.VaultQueueTest do
  @moduledoc """
  Writers take a vault folder's lock in the order they ask, each as soon
  as the one before lets it go, and wait no longer than they are allowed.
  `:global` alone keeps no queue: a writer slept for a random time of up
  to eight seconds between tries, and was measured taking the lock 7.2
  seconds after it was let go.
  """

  # Sync: one test stops the queue, which every writer uses.
  use ExUnit.Case, async: false

  alias Joseph.Vault
  alias Joseph.Vault.Queue

  # Holds the folder's lock in a process of its own until told to let go.
  defp hold(folder \\ :digests) do
    me = self()

    pid =
      spawn(fn ->
        Vault.locked(folder, fn ->
          send(me, {:holding, self()})

          receive do
            :let_go -> :ok
          end
        end)

        send(me, {:let_go_at, System.monotonic_time(:millisecond)})
      end)

    assert_receive {:holding, ^pid}, 1_000
    pid
  end

  # A writer that asks for the lock and says when it got it.
  defp writer(name, opts \\ [], folder \\ :digests) do
    me = self()

    spawn(fn ->
      result =
        Vault.locked(
          folder,
          fn ->
            send(me, {:got, name, System.monotonic_time(:millisecond)})
            :ran
          end,
          opts
        )

      send(me, {:done, name, result})
    end)
  end

  defp waiting(folder \\ :digests) do
    case Queue.lines()[folder] do
      %{waiting: n} -> n
      nil -> 0
    end
  end

  defp until_waiting(n, folder \\ :digests),
    do: eventually(fn -> waiting(folder) >= n end) || flunk("#{n} writers never waited")

  defp eventually(check, tries \\ 200) do
    cond do
      check.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(5)
        eventually(check, tries - 1)
    end
  end

  test "writers take the lock in the order they asked" do
    holder = hold()

    for name <- 1..6 do
      writer(name)
      until_waiting(name)
    end

    send(holder, :let_go)

    order =
      for _ <- 1..6 do
        assert_receive {:got, name, _at}, 2_000
        name
      end

    assert order == Enum.to_list(1..6)
  end

  test "the next writer takes the lock as soon as the one before lets it go" do
    holder = hold()
    writer(:next)
    until_waiting(1)

    # Long enough for `:global` to have backed off to sleeps of seconds.
    Process.sleep(1_500)
    send(holder, :let_go)

    assert_receive {:let_go_at, released}, 1_000
    assert_receive {:got, :next, got}, 2_000
    assert got - released < 100
  end

  test "a writer whose turn does not come in time is refused, and fun is not run" do
    holder = hold()
    started = System.monotonic_time(:millisecond)
    writer(:late, timeout: 200)

    assert_receive {:done, :late, {:error, :busy}}, 1_000
    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed >= 200 and elapsed < 700
    refute_received {:got, :late, _}
    assert waiting() == 0

    send(holder, :let_go)
    writer(:after)
    assert_receive {:done, :after, :ran}, 1_000
  end

  test "a writer that ends while it waits, or while it holds the lock, is taken out" do
    holder = hold()
    gone = writer(:gone)
    until_waiting(1)
    writer(:next)
    until_waiting(2)

    Process.exit(gone, :kill)
    Process.exit(holder, :kill)

    assert_receive {:done, :next, :ran}, 1_000
    refute_received {:got, :gone, _}
  end

  test "the folder is still held by one writer at a time when the queue starts again" do
    holder = hold()
    queue = Process.whereis(Queue)
    ref = Process.monitor(queue)
    Process.exit(queue, :kill)
    assert_receive {:DOWN, ^ref, :process, ^queue, :killed}

    assert eventually(fn -> Process.whereis(Queue) != nil end)

    # The queue has forgotten the holder and gives the next writer a turn
    # at once, but the lock is still held.
    writer(:next)
    Process.sleep(200)
    refute_received {:got, :next, _}

    send(holder, :let_go)
    assert_receive {:done, :next, :ran}, 1_000
  end

  test "a process that holds the lock takes it again at once, and keeps it" do
    me = self()

    result =
      Vault.locked(:digests, fn ->
        Vault.locked(:digests, fn -> :inner end, timeout: 0)
        writer(:other, timeout: 100)
        assert_receive {:done, :other, {:error, :busy}}, 1_000
        send(me, :still_held)
        :outer
      end)

    assert result == :outer
    assert_received :still_held
  end

  test "folders have queues of their own" do
    holder = hold(:digests)
    writer(:elsewhere, [timeout: 200], :inbox)
    assert_receive {:done, :elsewhere, :ran}, 1_000
    send(holder, :let_go)
  end
end
