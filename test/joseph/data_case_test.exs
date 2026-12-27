defmodule Joseph.DataCaseTest do
  # The sandbox is taken by hand here, as two tests in a row take it.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Joseph.Repo

  defp write do
    Repo.query!(
      "INSERT INTO preferences (key, value, inserted_at, updated_at) " <>
        "VALUES (?1, '1', datetime(), datetime())",
      ["data-case-test-#{System.unique_integer([:positive])}"]
    )
  end

  test "await_write_lock/0 returns when the last test's transaction has gone" do
    test = self()

    # The test before: it has written, and its transaction is rolled back
    # some time after it has ended.
    last =
      spawn(fn ->
        :ok = Sandbox.checkout(Repo)
        write()
        send(test, :written)
        Process.sleep(300)
      end)

    assert_receive :written, 5_000
    Joseph.DataCase.await_write_lock()
    refute Process.alive?(last)

    # The test after: it reads and then writes, which SQLite refuses at
    # once while another connection holds the lock.
    :ok = Sandbox.checkout(Repo)
    on_exit(fn -> Joseph.DataCase.await_write_lock() end)
    Repo.query!("SELECT count(*) FROM preferences")
    assert %{num_rows: 1} = write()
  end
end
