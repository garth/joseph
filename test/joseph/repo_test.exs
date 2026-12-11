defmodule Joseph.RepoTest do
  # Two real connections to the test database, outside the sandbox: inside
  # it every transaction is a savepoint on one shared connection, and
  # nothing contends. The table is the test's own and is dropped after.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Joseph.Repo

  @table "repo_contention_test"

  setup do
    unboxed(fn -> Repo.query!("CREATE TABLE IF NOT EXISTS #{@table} (n INTEGER)") end)
    on_exit(fn -> unboxed(fn -> Repo.query!("DROP TABLE IF EXISTS #{@table}") end) end)
  end

  test "transactions are immediate by default" do
    assert Repo.config()[:default_transaction_mode] == :immediate
    assert Repo.config()[:busy_timeout] >= 5_000
  end

  test "a deferred transaction that reads first fails when another connection writes" do
    assert {:error, %Exqlite.Error{message: message}} = read_then_write(mode: :deferred)
    assert message =~ ~r/busy|locked/i
  end

  test "the default transaction that reads first waits its turn and succeeds" do
    assert {:ok, :written} = read_then_write([])
    assert %{rows: [[2]]} = unboxed(fn -> Repo.query!("SELECT count(*) FROM #{@table}") end)
  end

  # A opens a transaction and reads. B then writes outside any transaction.
  # In deferred mode B's write goes through while A only reads, A waits for
  # that (B signals when it is written, so there is no guessing at a time),
  # and A's write cannot upgrade. In immediate mode A holds the write lock
  # from BEGIN, so B can only write once A has committed: A has nothing to
  # wait for, B comes after it whatever the timing, and both writes land.
  defp read_then_write(opts) do
    test = self()
    wait? = opts[:mode] == :deferred

    writer =
      Task.async(fn ->
        receive do: (:go -> :ok)
        unboxed(fn -> Repo.query!("INSERT INTO #{@table} (n) VALUES (2)") end)
        send(test, :b_written)
      end)

    result =
      unboxed(fn ->
        try do
          Repo.transaction(
            fn ->
              Repo.query!("SELECT count(*) FROM #{@table}")
              send(writer.pid, :go)

              if wait? do
                receive do: (:b_written -> :ok), after: (10_000 -> flunk("B never wrote"))
              end

              Repo.query!("INSERT INTO #{@table} (n) VALUES (1)")
              :written
            end,
            opts
          )
        rescue
          error in Exqlite.Error -> {:error, error}
        end
      end)

    Task.await(writer, 10_000)
    result
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
