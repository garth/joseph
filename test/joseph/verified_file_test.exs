defmodule Joseph.VerifiedFileTest do
  # Not async: the FIFO test fills more of the runtime's I/O threads than
  # there are, which would hold up other tests if it failed.
  use ExUnit.Case, async: false

  alias Joseph.VerifiedFile

  setup do
    base = Path.join(System.tmp_dir!(), "joseph-verified-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "sub"))
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base}
  end

  # Whether anything has the FIFO at `path` open for reading: opening its
  # write end without waiting works only then.
  defp reader?(path) do
    {_out, status} =
      System.cmd(
        "dd",
        [
          "if=/dev/null",
          "of=" <> path,
          "oflag=nonblock",
          "conv=notrunc,nocreat",
          "count=0",
          "status=none"
        ],
        stderr_to_stdout: true
      )

    status == 0
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end

  describe "a FIFO" do
    test "swapped in and renamed away once the open waits holds no I/O thread", %{base: base} do
      # More reads than the runtime has I/O threads: had any of these opens
      # been the runtime's own, each would hold a thread for ever, and the
      # read at the end would never come back.
      count = :erlang.system_info(:dirty_io_schedulers) + 2
      test = self()

      reads =
        for n <- 1..count do
          target = Path.join(base, "sub/#{n}.png")
          away = Path.join(base, "away-#{n}")
          File.write!(target, "hello")

          swap = fn path ->
            File.rm!(path)
            {_, 0} = System.cmd("mkfifo", [path])

            # Once the open has had time to start waiting, the FIFO goes
            # elsewhere, out of reach of anything that looks for it by
            # its name.
            spawn(fn ->
              Process.sleep(150)
              File.rename!(path, away)
              send(test, {:moved, n})
            end)
          end

          Task.async(fn ->
            {VerifiedFile.read_whole(base, ["sub", "#{n}.png"], 100,
               before_open: swap,
               open_timeout: 400,
               timeout: 3_000
             ), away}
          end)
        end

      results = Task.await_many(reads, 10_000)

      for n <- 1..count, do: assert_receive({:moved, ^n}, 5_000)

      for {result, _away} <- results, do: assert({:error, :not_found} = result)

      # A file read now still comes back at once.
      File.write!(Path.join(base, "plain.txt"), "plain")

      assert {:ok, "plain"} ==
               Task.async(fn -> File.read(Path.join(base, "plain.txt")) end)
               |> Task.await(2_000)

      assert {:ok, "plain"} = VerifiedFile.read_whole(base, ["plain.txt"], 100)

      # And nothing is left waiting on a FIFO: the helpers that opened them
      # have gone.
      for {_result, away} <- results do
        assert eventually(fn -> not reader?(away) end), "something still reads #{away}"
      end
    end
  end

  describe "a second name" do
    test "the vault's own kept copy is allowed with backup: true, any other is not", %{
      base: base
    } do
      path = Path.join(base, "sub/data.json")
      File.write!(path, "{}")

      # As Joseph.Vault.commit/2 leaves it for a moment while it replaces
      # the file.
      File.ln!(path, Path.join(base, "sub/.data.json.AbCd_-12.old"))

      assert {:ok, "{}"} = VerifiedFile.read_whole(base, ["sub", "data.json"], 10, backup: true)
      assert {:error, :not_found} = VerifiedFile.read_whole(base, ["sub", "data.json"], 10)

      # A kept copy of another file, or one in another folder, is a second
      # name like any other.
      File.rm!(Path.join(base, "sub/.data.json.AbCd_-12.old"))
      File.ln!(path, Path.join(base, "sub/.other.json.AbCd_-12.old"))

      assert {:error, :not_found} =
               VerifiedFile.read_whole(base, ["sub", "data.json"], 10, backup: true)

      File.rm!(Path.join(base, "sub/.other.json.AbCd_-12.old"))
      File.ln!(path, Path.join(base, ".data.json.AbCd_-12.old"))

      assert {:error, :not_found} =
               VerifiedFile.read_whole(base, ["sub", "data.json"], 10, backup: true)
    end
  end
end
