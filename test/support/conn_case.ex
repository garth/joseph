defmodule JosephWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. The database is SQLite,
  which has one writer, so these tests cannot be `async: true`.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint JosephWeb.Endpoint

      use JosephWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import JosephWeb.ConnCase
    end
  end

  setup tags do
    Joseph.DataCase.setup_sandbox(tags)
    conn = Phoenix.ConnTest.build_conn()

    # Tests act as a logged-in browser unless tagged `:logged_out`.
    if tags[:logged_out] do
      {:ok, conn: conn}
    else
      {conn, device} = log_in(conn)
      {:ok, conn: conn, device: device}
    end
  end

  @doc "Logs the connection in as a new device, the way a login link does."
  def log_in(conn, method \\ "link") do
    {:ok, device, token} =
      case method do
        "link" ->
          "/login/link/" <> link = URI.parse(Joseph.Auth.create_login_link().url).path
          Joseph.Auth.redeem_login_link(link, "Test browser")

        "password" ->
          :ok = Joseph.Auth.set_password("correct horse battery")
          Joseph.Auth.log_in_with_password("correct horse battery", "Test browser")
      end

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session("device_token", token)

    {conn, device}
  end

  @doc """
  The address of a page that is not the dashboard and needs nothing set
  up beyond Joseph's conversation: that conversation's page in History.
  For a test that needs some page other than `/`, now that Memory and
  Schedules are overlays. It starts Joseph's session if it is not running.
  """
  def other_page do
    {:ok, session} = Joseph.Coordinator.ensure_started()
    "/history/#{Joseph.Sessions.get_session(session.id).conversation}"
  end
end
