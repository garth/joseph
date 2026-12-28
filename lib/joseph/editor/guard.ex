defmodule Joseph.Editor.Guard do
  @moduledoc """
  Ends what the editor (`Joseph.Editor`) is running when a device is
  logged out, and keeps the editor shut until that is done.

  Closing a browser's websocket ends nothing in the editor: its
  terminals and extension hosts are processes of the editor's own, kept
  for a browser that comes back, and the editor cannot say which browser
  started which. So a logout restarts the whole editor. `restart/0`, which
  `Joseph.Auth.revoke_device/1` calls before it revokes a device and
  again after:

    1. notes which run of the editor is the one to end (`identity/0`)
       and holds the editor shut: while `held?/0`, `JosephWeb.EditorProxy`
       passes nothing on, for any device, and cuts what it was passing;
    2. writes the hold to a file (`:hold_file`, below), so that it
       outlives the server;
    3. tells every open websocket of the editor to close
       (`subscribe/0`), so no browser goes on talking to the old process;
    4. asks for the restart by writing the file `config :joseph, :editor,
       restart_file:` names (`JOSEPH_EDITOR_RESTART_FILE`), which a systemd
       path unit watches (`joseph-editor-restart` in `nix/module.nix`).

  A hold on the run that is still there is not taken twice: a second
  logout before the editor has restarted changes nothing. With an editor
  configured there is always a hold, whether or not the editor can be
  seen: a terminal can remove the editor's socket and leave the editor
  running.

  ## When the editor opens again

  This process looks every `:restart_poll` ms, whether or not it knows of
  a hold, so one taken while it was away is never missed. It lets go of a
  hold only when it sees another run of the editor than the one held:
  `identity/0` is there, is not the held one, and the editor's socket is
  there. An identity that cannot be read is never taken for a restart.
  When the run was not known as the hold was taken (no socket, no run
  file), the first one seen is taken as the one to end and the restart is
  asked for again, so a hold is only ever let go on a change from one run
  to another. While the held run is still there, the restart is asked for
  again every `:restart_again` ms. With no restart file the editor stays
  shut until someone restarts it, which is logged as an error.

  ## What tells one run from the next

  `config :joseph, :editor, run_file:` (`JOSEPH_EDITOR_RUN_FILE`) names a
  file whose contents differ for each run of the editor. The NixOS module
  has systemd write the unit's invocation ID there as root before each
  start, in a folder the server's user cannot write to, so that user
  cannot forge the run file. It can still delete the hold file and the
  mark in the database and restart the server (see below). Without a run
  file the identity is the socket's device, inode and change time, which
  a process of that user can change (`touch`, or a socket of its own in
  its place), so it then proves less.

  ## What the hold outlives

  The hold is kept in `:persistent_term`, so it outlives a crash of this
  process, and in `:hold_file` (`JOSEPH_EDITOR_HOLD_FILE`, or
  `editor-hold` in the runtime location), so it outlives the server: a
  server that starts with that file is held from its first request and
  asks for the restart again. A hold file that cannot be read is a hold.
  The hold is taken before the device is revoked, so a server that stops
  between the two starts held, and the worst a crash does is restart the
  editor for a logout that did not happen.

  The file can fail to be written, and a logout is not refused for that.
  So the write that revokes a device also marks in its row that a restart
  is owed (`Joseph.Auth.editor_restart_owed?/0`): the one is never in the
  database without the other. The mark is taken off when the hold is let
  go. A server that starts with a mark is held, whatever the file says,
  and one that is running looks for a mark every hour
  (`Joseph.Auth.Expiry`).
  The mark does not name a run, so the editor that is there is the one to
  end, and at worst it is restarted once more than it had to be.

  ## What it does not do

  A restart ends every device's terminals in the editor, not only the
  revoked device's. And it ends what is in the editor's control group,
  which is what a terminal starts in the ordinary way. It does not
  contain someone who had a shell there: a process can leave the control
  group before the restart (`systemd-run --user`, a tmux server of the
  same user, cron), and one running as the server's user can delete the
  hold file and the mark. The login is the boundary, as it is for a
  task's terminal.
  """

  use GenServer

  require Logger

  alias Joseph.Editor

  @key {__MODULE__, :hold}
  @lock {__MODULE__, :lock}
  @topic "editor:guard"
  @poll 250
  @again 10_000
  @unknown "unknown"
  # A run file holds a short ID; anything longer is not one.
  @max_run_file 256

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Whether the editor is held shut while it restarts."
  def held?, do: hold() != :open

  @doc """
  Subscribes the caller to `{:editor, :restarting}`, sent when the editor
  is about to be restarted.
  """
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc """
  What tells one run of the editor from the next, as a string, or `nil`
  when it cannot be told: `run:<contents>` from the run file when one is
  configured, and otherwise `socket:<device>:<inode>:<change time>` from
  the editor's socket. See the moduledoc for what each is worth.
  """
  def identity do
    case setting(:run_file) do
      file when is_binary(file) and file != "" -> run_identity(file)
      _ -> socket_identity()
    end
  end

  defp run_identity(file) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_run_file <-
           File.lstat(file),
         {:ok, contents} <- File.read(file),
         id = String.trim(contents),
         true <- id =~ ~r/\A[\x21-\x7e]{1,128}\z/ do
      "run:" <> id
    else
      _ -> nil
    end
  end

  defp socket_identity do
    case socket_stat() do
      {:ok, %File.Stat{major_device: device, inode: inode, ctime: ctime}} ->
        "socket:#{device}:#{inode}:#{ctime}"

      _ ->
        nil
    end
  end

  defp socket_stat do
    case Editor.socket() do
      socket when is_binary(socket) -> File.lstat(socket, time: :posix)
      _ -> {:error, :enoent}
    end
  end

  @doc """
  Restarts the editor, as the moduledoc describes: `:none` when no editor
  is configured, so there is nothing to end, and otherwise `:asked`, with
  the editor held shut from this call on. The hold is taken in the
  caller's own process and does not wait for this one.
  """
  def restart do
    if Editor.socket() do
      locked(fn ->
        identity = identity()

        case loaded() do
          # The run that is there is already to be ended.
          {:held, ^identity, _asked} ->
            :asked

          _ ->
            put({:held, identity, now()})
            Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, {:editor, :restarting})
            ask()
            :asked
        end
      end)
    else
      :none
    end
  end

  @doc false
  # For tests: lets go of a hold, whatever the editor is.
  def reset, do: locked(&open/0)

  @doc false
  # For tests: forgets what this run of the server knows of the hold, as a
  # restart of the server does. The hold file stays.
  def forget, do: locked(fn -> :persistent_term.erase(@key) end)

  # The hold: `:open`, or `{:held, identity, asked}` with the identity of
  # the run to end (`nil` when it was not known) and when the restart was
  # asked for, on the monotonic clock (`nil` for a hold read from the file,
  # which this run of the server has not asked for yet).
  defp hold do
    case :persistent_term.get(@key, :unloaded) do
      :unloaded -> locked(&loaded/0)
      hold -> hold
    end
  end

  # As `hold/0`, for a caller that has the lock.
  defp loaded do
    case :persistent_term.get(@key, :unloaded) do
      :unloaded ->
        hold = read_hold()
        :persistent_term.put(@key, hold)
        hold

      hold ->
        hold
    end
  end

  # Every change of the hold is made by one process at a time, so a hold
  # just taken is never let go by a check that began before it.
  defp locked(fun), do: :global.trans({@lock, self()}, fun, [node()])

  defp put(:open) do
    restarted()
    open()
  end

  defp put({:held, identity, _asked} = hold) do
    # Shut for this run of the server first, then for the next.
    :persistent_term.put(@key, hold)
    file = hold_file()

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- Joseph.PrivateFile.write(file, (identity || @unknown) <> "\n") do
      :ok
    else
      {:error, reason} ->
        Logger.error(
          "Editor: could not write the hold file (#{Joseph.Failure.name(reason)}); " <>
            "after a restart the server has only the database to tell it of a logout"
        )
    end
  end

  defp open do
    case File.rm(hold_file()) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> Logger.error("Editor: could not remove the hold file (#{reason})")
    end

    :persistent_term.put(@key, :open)
  end

  # What was kept of a hold. A logout whose restart is owed says no more
  # than that, so it is a hold on whichever run is there.
  defp read_hold, do: if(owed?(), do: {:held, nil, nil}, else: read_file())

  # A database that does not answer is a hold, as a file that cannot be
  # read is. With no editor there is nothing to ask about.
  defp owed? do
    Editor.socket() != nil and Joseph.Auth.editor_restart_owed?()
  rescue
    error -> unread(:error, error, __STACKTRACE__)
  catch
    :exit, reason -> unread(:exit, reason, __STACKTRACE__)
  end

  defp unread(kind, reason, stacktrace) do
    Logger.error(
      "Editor: could not read whether a restart is owed, so it is held shut and restarted: " <>
        Joseph.Failure.describe(kind, reason, stacktrace)
    )

    true
  end

  # A mark that stays costs one restart of the editor more, when the
  # server next starts or `Joseph.Auth.Expiry` next looks.
  defp restarted do
    if Editor.socket(), do: Joseph.Auth.editor_restarted()
    :ok
  rescue
    error -> still_marked(:error, error, __STACKTRACE__)
  catch
    :exit, reason -> still_marked(:exit, reason, __STACKTRACE__)
  end

  defp still_marked(kind, reason, stacktrace) do
    Logger.error(
      "Editor: could not record that it has restarted: " <>
        Joseph.Failure.describe(kind, reason, stacktrace)
    )
  end

  # What the file says. Anything but no file at all is a hold.
  defp read_file do
    file = hold_file()

    case File.lstat(file) do
      {:error, :enoent} ->
        :open

      {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_run_file + 16 ->
        case File.read(file) do
          {:ok, contents} -> {:held, held_identity(String.trim(contents)), nil}
          {:error, _reason} -> {:held, nil, nil}
        end

      _ ->
        {:held, nil, nil}
    end
  end

  defp held_identity("run:" <> _ = identity), do: identity
  defp held_identity("socket:" <> _ = identity), do: identity
  defp held_identity(_other), do: nil

  defp hold_file do
    case setting(:hold_file) do
      file when is_binary(file) and file != "" -> file
      _ -> Path.join(Joseph.Paths.get(:runtime), "editor-hold")
    end
  end

  # Writes the restart file. A server with none can only wait.
  defp ask do
    case setting(:restart_file) do
      file when is_binary(file) and file != "" ->
        case File.write(file, DateTime.to_iso8601(DateTime.utc_now())) do
          :ok ->
            Logger.info("Editor: asked for a restart after a logout")

          {:error, reason} ->
            Logger.error(
              "Editor: could not ask for a restart (#{Joseph.Failure.name(reason)}); it stays shut"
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
    schedule()
    {:ok, %{hold: :open, asked_at: nil}}
  end

  @impl true
  def handle_info(:check, state) do
    schedule()

    case hold() do
      :open ->
        {:noreply, %{state | hold: :open, asked_at: nil}}

      hold ->
        # With no editor configured the proxy serves nothing, and there is
        # nothing to ask for or to see. The hold stands for when there is.
        if Editor.socket(),
          do: {:noreply, check(hold, seen(state, hold))},
          else: {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A hold this process has not seen before was asked for when it says.
  defp seen(%{hold: hold} = state, hold), do: state
  defp seen(state, {:held, _identity, asked} = hold), do: %{state | hold: hold, asked_at: asked}

  defp check({:held, held, _asked} = hold, state) do
    identity = identity()

    cond do
      # Nothing to tell by: not a restart.
      identity == nil ->
        again(state)

      # The run was not known when the hold was taken, or was told another
      # way. This one may be the old one, so it is the one to end.
      held == nil or kind(held) != kind(identity) ->
        adopt(hold, identity, state)

      identity == held ->
        again(state)

      # Another run, which is not listening yet.
      match?({:error, _}, socket_stat()) ->
        state

      true ->
        release(hold, state)
    end
  end

  defp kind(identity), do: identity |> String.split(":", parts: 2) |> hd()

  defp adopt(hold, identity, state) do
    locked(fn ->
      if loaded() == hold do
        Logger.warning("Editor: held shut with its run unknown; asking for a restart of this one")
        put({:held, identity, now()})
        ask()
      end
    end)

    state
  end

  defp release(hold, state) do
    locked(fn ->
      # Not when another logout has taken a hold of its own since.
      if loaded() == hold do
        put(:open)
        Logger.info("Editor: restarted, open again")
      end
    end)

    state
  end

  defp again(%{asked_at: nil} = state) do
    Logger.warning("Editor: held shut since before the server started; asking for a restart")
    ask()
    %{state | asked_at: now()}
  end

  # With no restart file there is nobody to ask, and it was said once.
  defp again(state) do
    if setting(:restart_file) not in [nil, ""] and
         now() - state.asked_at >= setting(:restart_again, @again) do
      Logger.warning("Editor: still not restarted, asking again")
      ask()
      %{state | asked_at: now()}
    else
      state
    end
  end

  defp schedule, do: Process.send_after(self(), :check, setting(:restart_poll, @poll))

  defp setting(key, default \\ nil),
    do: Application.get_env(:joseph, :editor, [])[key] || default

  defp now, do: System.monotonic_time(:millisecond)
end
