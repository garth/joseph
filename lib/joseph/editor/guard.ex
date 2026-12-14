defmodule Joseph.Editor.Guard do
  @moduledoc """
  Ends what the editor (`Joseph.Editor`) is running when a device is
  logged out, and keeps the editor shut until that is done.

  Closing a browser's websocket ends nothing in the editor: its
  terminals and extension hosts are processes of the editor's own, kept
  for a browser that comes back, and the editor cannot say which browser
  started which. So a logout restarts the whole editor. `restart/0`, which
  `Joseph.Auth.revoke_device/1` calls for every device it revokes:

    1. notes the editor process that is running, by its socket
       (`identity/0`), and holds the editor shut: while `held?/0`,
       `JosephWeb.EditorProxy` passes nothing on, for any device;
    2. tells every open websocket of the editor to close
       (`subscribe/0`), so no browser goes on talking to the old process;
    3. asks for the restart by writing the file `config :joseph, :editor,
       restart_file:` names (`JOSEPH_EDITOR_RESTART_FILE`), which a systemd
       path unit watches (`joseph-editor-restart` in `nix/module.nix`).

  The process then looks at the socket every `:restart_poll` ms and lets
  the editor open again only once the socket is another one: it has gone
  and come back, or it is a different file. While the old one is still
  there it asks again every `:restart_again` ms. With no restart file the
  editor stays shut until someone restarts it, which is logged as an
  error: nothing is opened on the word of a restart that was never asked
  for.

  The hold is kept in `:persistent_term`, so it outlives a crash of this
  process, which picks it up again when it starts. It does not outlive
  the server itself. A restart asked for just before the server stops is
  still carried out, since the path unit needs nothing from the server
  once the file is written.

  A restart ends every device's terminals in the editor, not only the
  revoked device's.
  """

  use GenServer

  require Logger

  alias Joseph.Editor

  @key {__MODULE__, :held}
  @topic "editor:guard"
  @poll 250
  @again 10_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Whether the editor is held shut while it restarts."
  def held?, do: :persistent_term.get(@key, nil) != nil

  @doc """
  Subscribes the caller to `{:editor, :restarting}`, sent when the editor
  is about to be restarted.
  """
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc """
  What tells one run of the editor from the next: its socket's device,
  inode and change time, or `nil` when there is no socket (no editor is
  configured, or none is running).
  """
  def identity do
    with socket when is_binary(socket) <- Editor.socket(),
         {:ok, %File.Stat{major_device: device, inode: inode, ctime: ctime}} <-
           File.lstat(socket, time: :posix) do
      {device, inode, ctime}
    else
      _ -> nil
    end
  end

  @doc """
  Restarts the editor, as the moduledoc describes: `:none` when no editor
  is running, so there is nothing to end, and otherwise `:asked`, with the
  editor held shut from this call on.
  """
  def restart do
    GenServer.call(__MODULE__, :restart)
  catch
    # This process is away. The door is shut all the same, and the
    # process sees the hold when it is back.
    :exit, _reason -> hold()
  end

  @doc false
  # For tests: lets go of a hold, whatever the editor's socket is.
  def reset, do: GenServer.call(__MODULE__, :reset)

  # Shuts the door, then tells the browsers, then asks for the restart.
  defp hold do
    case identity() do
      nil ->
        :none

      identity ->
        :persistent_term.put(@key, identity)
        Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, {:editor, :restarting})
        ask()
        :asked
    end
  end

  # Writes the restart file. A server with none can only wait.
  defp ask do
    case Application.get_env(:joseph, :editor, [])[:restart_file] do
      file when is_binary(file) and file != "" ->
        case File.write(file, DateTime.to_iso8601(DateTime.utc_now())) do
          :ok ->
            Logger.info("Editor: asked for a restart after a logout")

          {:error, reason} ->
            Logger.error(
              "Editor: could not ask for a restart (#{inspect(reason)}); it stays shut"
            )
        end

      _ ->
        Logger.error(
          "Editor: a device was logged out and no restart file is set " <>
            "(JOSEPH_EDITOR_RESTART_FILE); the editor stays shut until it is restarted"
        )
    end
  end

  @impl true
  def init(_opts) do
    held = :persistent_term.get(@key, nil)
    if held, do: schedule()
    {:ok, %{held: held, gone?: false, asked_at: now()}}
  end

  @impl true
  def handle_call(:restart, _from, state) do
    case hold() do
      :none ->
        {:reply, :none, state}

      :asked ->
        unless state.held, do: schedule()
        held = :persistent_term.get(@key)
        {:reply, :asked, %{state | held: held, gone?: false, asked_at: now()}}
    end
  end

  def handle_call(:reset, _from, state) do
    :persistent_term.erase(@key)
    {:reply, :ok, %{state | held: nil, gone?: false}}
  end

  @impl true
  def handle_info(:check, %{held: nil} = state), do: {:noreply, state}

  def handle_info(:check, %{held: held} = state) do
    case identity() do
      nil ->
        schedule()
        {:noreply, %{state | gone?: true}}

      ^held when not state.gone? ->
        schedule()
        {:noreply, again(state)}

      _another ->
        :persistent_term.erase(@key)
        Logger.info("Editor: restarted, open again")
        {:noreply, %{state | held: nil, gone?: false}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp again(state) do
    if now() - state.asked_at >= setting(:restart_again, @again) do
      Logger.warning("Editor: still not restarted, asking again")
      ask()
      %{state | asked_at: now()}
    else
      state
    end
  end

  defp schedule, do: Process.send_after(self(), :check, setting(:restart_poll, @poll))

  defp setting(key, default), do: Application.get_env(:joseph, :editor, [])[key] || default

  defp now, do: System.monotonic_time(:millisecond)
end
