defmodule Joseph.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. The database is SQLite,
  which has one writer, so these tests cannot be `async: true`.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      alias Joseph.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Joseph.DataCase
    end
  end

  setup tags do
    Joseph.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc """
  Sets up the sandbox based on the test tags.
  """
  def setup_sandbox(tags) do
    # SQLite has one writer. A test holds its transaction open until it
    # ends, so a second test that writes at the same time waits for the
    # lock and fails with "Database busy" when the machine is slow.
    if tags[:async] do
      raise "tests that use the database cannot be async: SQLite has one writer"
    end

    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Joseph.Repo, shared: not tags[:async])
    # Wrong passwords in one test must not hold up logging in in the next.
    Joseph.Auth.Throttle.succeeded()

    on_exit(fn ->
      # No session process or dispatch may outlive the connection.
      Joseph.SessionHelpers.stop_sessions()
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
    end)
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
