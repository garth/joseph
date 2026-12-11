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

  @doc "The tmux session name for a Joseph session."
  def name(%Session{id: id}), do: "joseph-" <> id

  @doc """
  Starts `argv` in a new detached tmux session, in directory `cwd` and with
  `env` added to its environment.
  """
  def start(%Session{} = session, argv, cwd, env) do
    env_args = Enum.flat_map(env, fn {key, value} -> ["-e", "#{key}=#{value}"] end)

    args =
      ["new-session", "-d", "-s", name(session), "-x", "200", "-y", "50", "-c", cwd] ++
        env_args ++ argv

    with {:ok, _} <- tmux(args), do: :ok
  end

  def alive?(%Session{} = session) do
    match?({:ok, _}, tmux(["has-session", "-t", target(session)]))
  end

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
