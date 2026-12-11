defmodule Joseph.ServerStatusTest do
  use ExUnit.Case, async: true

  alias Joseph.ServerStatus

  @gb 1024 * 1024 * 1024

  defp sources(cpu, memory), do: %{cpu: cpu, memory: memory}

  describe "sample/1" do
    test "takes CPU from cpu_sup and memory in use as the total less what is available" do
      sample =
        ServerStatus.sample(
          sources(fn -> 23.4 end, fn ->
            [system_total_memory: 64 * @gb, available_memory: 16 * @gb, free_memory: 1 * @gb]
          end)
        )

      assert sample.cpu == 23.4
      assert sample.memory == 75.0
      assert sample.memory_used == 48 * @gb
      assert sample.memory_total == 64 * @gb
      assert %DateTime{} = sample.at
    end

    test "counts the page cache and buffers as free when the host gives no available figure" do
      sample =
        ServerStatus.sample(
          sources(fn -> 0 end, fn ->
            [
              total_memory: 100,
              free_memory: 20,
              cached_memory: 30,
              buffered_memory: 10
            ]
          end)
        )

      assert sample.cpu == 0.0
      assert sample.memory == 40.0
    end

    test "gives nil, and does not crash, when os_mon is not running" do
      sample =
        ServerStatus.sample(
          sources(
            fn -> exit({:noproc, {GenServer, :call, [:cpu_sup]}}) end,
            fn -> raise "no memsup" end
          )
        )

      assert %ServerStatus{cpu: nil, memory: nil, memory_used: nil, memory_total: nil} = sample
      assert ServerStatus.label(sample.cpu) == "—"
    end

    test "gives nil for an answer it does not understand" do
      sample = ServerStatus.sample(sources(fn -> {:error, :not_available} end, fn -> [] end))
      assert sample.cpu == nil
      assert sample.memory == nil
    end
  end

  describe "the sampler" do
    test "keeps the latest sample and broadcasts it, while os_mon is missing too" do
      ServerStatus.subscribe()
      name = :"server_status_#{System.unique_integer([:positive])}"
      broken = sources(fn -> exit(:noproc) end, fn -> exit(:noproc) end)

      assert ServerStatus.current(name) == %ServerStatus{}

      pid = start_supervised!({ServerStatus, name: name, interval: 10, sources: broken})

      assert_receive {:server_status, %ServerStatus{cpu: nil, memory: nil, at: %DateTime{}}},
                     2_000

      assert_receive {:server_status, %ServerStatus{}}, 2_000
      assert Process.alive?(pid)
      assert %ServerStatus{cpu: nil, at: %DateTime{}} = ServerStatus.current(name)
    end

    test "current/1 is empty when no sampler runs" do
      assert ServerStatus.current(:no_such_sampler) == %ServerStatus{}
    end
  end

  test "label/1 and gigabytes/1" do
    assert ServerStatus.label(23.4) == "23%"
    assert ServerStatus.label(99.6) == "100%"
    assert ServerStatus.label(nil) == "—"
    assert ServerStatus.gigabytes(37 * @gb + div(@gb, 10)) == "37.1 GB"
  end
end
