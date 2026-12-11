defmodule Joseph.LogMetadataTest do
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.Sessions.Server

  test "a session process tags its log lines with the session" do
    session = create_session()
    {:ok, _} = Joseph.Sessions.set_status(session.id, "starting")
    pid = GenServer.whereis(Server.via(session.id))
    assert is_pid(pid)

    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    id = session.id
    assert %{session_id: ^id} = dictionary[:"$logger_metadata$"]
  end

  test "the log format includes the session" do
    assert :session_id in Application.get_env(:logger, :default_formatter)[:metadata]

    Logger.metadata(session_id: "abc")

    log =
      capture_log([format: "$metadata$message", metadata: [:session_id]], fn ->
        require Logger
        Logger.warning("hello")
      end)

    assert log =~ "session_id=abc hello"
  end
end
