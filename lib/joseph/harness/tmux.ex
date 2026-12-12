defmodule Joseph.Harness.Tmux do
  @moduledoc """
  Runs agents in tmux sessions on a tmux server of Joseph's own, separate
  from any tmux the user runs. Each Joseph session has one tmux session,
  which ends when the agent's process exits.

  Configuration, under `config :joseph, Joseph.Harness.Tmux`: `:command`
  (the tmux binary) and `:socket` (the tmux server's socket name).
  """

  alias Joseph.Sessions.Session

  # Long enough for an agent's terminal UI to finish taking in a paste
  # before the Enter that submits it.
  @paste_settle_ms 300

  @launcher "launch.sh"

  @doc "The tmux session name for a Joseph session."
  def name(%Session{id: id}), do: "joseph-" <> id

  @doc """
  Starts `argv` in a new detached tmux session, in directory `cwd`.

  Nothing is passed in tmux's own environment options: what goes on
  tmux's command line can be read by anyone on the machine while it runs,
  and tmux keeps a session's variables for anyone who can reach its
  server. An agent's environment goes in its launcher (`launcher/3`).
  """
  def start(%Session{} = session, argv, cwd) do
    args =
      ["new-session", "-d", "-s", name(session), "-x", "200", "-y", "50", "-c", cwd] ++ argv

    case tmux(args) do
      {:ok, _} ->
        :ok

      error ->
        # A launcher that never ran still holds the environment.
        with [_sh, path] <- argv, @launcher <- Path.basename(path), do: File.rm(path)
        error
    end
  end

  @doc """
  Writes `launch.sh` in `runtime_dir`, which exports `env` and runs
  `argv`, and returns the command that runs it.

  The command goes in a file because tmux refuses one longer than about
  16 kB ("command too long"), and the environment goes there so that the
  session's token is on no command line. The file can be read by its
  owner alone from the moment it is made, in a folder only the owner may
  enter, and is written beside itself and renamed into place, so a link
  left at its name is replaced, not written through
  (`Joseph.PrivateFile`). The script removes itself as it starts (the
  shell goes on reading the file it has open), so the token is not left
  on disk for the agent's life or after it; `remove_launcher/1` removes
  one that never ran.
  """
  def launcher(runtime_dir, argv, env) do
    path = Path.join(runtime_dir, @launcher)

    exports =
      for {key, value} <- Enum.sort(env), value != nil do
        unless key =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, do: raise(ArgumentError, "bad name #{key}")
        ["export ", key, "=", shell_quote(to_string(value)), "\n"]
      end

    Joseph.PrivateFile.write!(path, [
      ~s(rm -f -- "$0"\n),
      exports,
      "exec ",
      Enum.map_join(argv, " ", &shell_quote/1),
      "\n"
    ])

    [System.find_executable("sh") || "/bin/sh", path]
  end

  @doc "Removes the launcher in `runtime_dir` if it is still there."
  def remove_launcher(runtime_dir) do
    File.rm(Path.join(runtime_dir, @launcher))
    :ok
  end

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  @doc "Whether the session's tmux session is there for certain (see `presence/1`)."
  def alive?(%Session{} = session), do: presence(session) == :alive

  @doc """
  Whether the session's tmux session is there: `:alive`, `:gone` when
  tmux says it has no such session or its server is not running, or
  `{:error, reason}` when tmux could not be asked (the command failed in
  another way, or could not be run). A check that failed says nothing
  about the agent.
  """
  def presence(%Session{} = session) do
    probe_result(tmux(["has-session", "-t", target(session)]))
  end

  @doc """
  The session's agent as a harness's `status/1` gives it: `:running`,
  `:exited`, or `:unknown` when tmux could not be asked.
  """
  def status(%Session{} = session) do
    case presence(session) do
      :alive -> :running
      :gone -> :exited
      {:error, _reason} -> :unknown
    end
  end

  # What tmux says when the session is not there: it has no such session,
  # or no server answers at the socket (no socket file, or one left by a
  # server that has gone).
  @gone ~r/can't find session|session not found|no server running|error connecting to .*\((No such file or directory|Connection refused)\)/

  @doc false
  # What tmux's answer to `has-session` says about the session.
  def probe_result({:ok, _output}), do: :alive

  def probe_result({:error, {:tmux, output}}) when is_binary(output) do
    if output =~ @gone, do: :gone, else: {:error, {:tmux, output}}
  end

  def probe_result({:error, reason}), do: {:error, reason}

  @doc """
  Types `text` into the session and presses Enter. The text goes in as one
  paste, so line breaks in it do not submit it early.
  """
  def submit(%Session{} = session, text, runtime_dir) do
    buffer = name(session)
    file = Path.join(runtime_dir, "input")
    File.write!(file, text)

    with {:ok, _} <- tmux(["load-buffer", "-b", buffer, file]),
         {:ok, _} <- tmux(["paste-buffer", "-p", "-d", "-b", buffer, "-t", pane(session)]),
         :ok <- Process.sleep(@paste_settle_ms),
         {:ok, _} <- tmux(["send-keys", "-t", pane(session), "Enter"]) do
      :ok
    end
  after
    File.rm(Path.join(runtime_dir, "input"))
  end

  def send_key(%Session{} = session, key) do
    with {:ok, _} <- tmux(["send-keys", "-t", pane(session), key]), do: :ok
  end

  def kill(%Session{} = session) do
    tmux(["kill-session", "-t", target(session)])
    :ok
  end

  @doc """
  Ends the session's agent, as `kill/1` does, and removes the files in
  its runtime folder that hold its token, `names` besides the launcher:
  they are written again when it is resumed.
  """
  def stop(%Session{id: id} = session, names \\ []) do
    kill(session)

    try do
      runtime = Path.join(Joseph.Paths.get(:runtime), id)
      Enum.each([@launcher | names], &File.rm(Path.join(runtime, &1)))
    rescue
      _ -> :ok
    end

    :ok
  end

  @doc """
  The visible screen as text. With `escapes: true` the text keeps its
  colours and attributes as control sequences.
  """
  def capture(%Session{} = session, opts \\ []) do
    escapes = if Keyword.get(opts, :escapes, false), do: ["-e"], else: []
    tmux(["capture-pane", "-p"] ++ escapes ++ ["-t", pane(session)])
  end

  @doc "Whether the program in the session's pane has asked for pastes to be bracketed."
  def bracketed_paste?(%Session{} = session) do
    match?(
      {:ok, "1" <> _},
      tmux(["display-message", "-p", "-t", pane(session), "\#{bracket_paste_flag}"])
    )
  end

  @doc "The text of the paste buffer `name`, exactly as it was copied."
  def buffer(name) when is_binary(name) do
    tmux(["show-buffer", "-b", name])
  end

  @doc """
  When the session's window last showed anything new, as tmux has it, or
  `nil` if tmux cannot say.
  """
  def last_output(%Session{} = session) do
    with {:ok, output} <-
           tmux(["display-message", "-p", "-t", pane(session), "\#{window_activity}"]),
         {seconds, _rest} <- Integer.parse(String.trim(output)),
         {:ok, at} <- DateTime.from_unix(seconds) do
      at
    else
      _ -> nil
    end
  end

  @doc "The path of the tmux binary."
  def executable do
    command = Keyword.get(config(), :command, "tmux")
    System.find_executable(command) || command
  end

  @doc "The arguments that attach a control-mode client to the session."
  def control_args(%Session{} = session) do
    ["-L", Keyword.get(config(), :socket, "joseph"), "-C", "attach", "-t", target(session)]
  end

  defp config, do: Application.get_env(:joseph, __MODULE__, [])

  # The `=` makes tmux match the name exactly instead of by prefix.
  defp target(session), do: "=" <> name(session)

  # The trailing colon makes it a pane target: the session's active pane.
  defp pane(session), do: target(session) <> ":"

  defp tmux(args) do
    command = Keyword.get(config(), :command, "tmux")
    socket = Keyword.get(config(), :socket, "joseph")

    case System.cmd(command, ["-L", socket | args], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, {:tmux, String.trim(output)}}
    end
  rescue
    error in ErlangError -> {:error, {:tmux, error.original}}
  end
end
