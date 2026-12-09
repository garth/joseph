defmodule Joseph.Harness do
  @moduledoc """
  The interface every harness adapter implements, and the lookup from a
  session's `harness` name to its adapter.

  Adapters are registered under `config :joseph, :harnesses` as a map of
  name to module. A session is started, resumed and messaged only through
  the adapter named in its registry row, so it never crosses harnesses.

  An adapter does not report what the agent is doing. The agent reports
  through MCP, and the harness signals turn boundaries with
  `Joseph.Sessions.signal/3`.
  """

  alias Joseph.MCP
  alias Joseph.Paths
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @typedoc """
  What an adapter needs to launch an agent for a session:

    * `:cwd` is the directory the agent works in
    * `:trust_dir` is the directory to mark as trusted in a harness that
      asks before it works somewhere new. For a scratch area it is the
      scratch location, which holds `:cwd`. For a git worktree it is the
      repository the worktree belongs to, because that is the one Claude
      Code asks about
    * `:runtime_dir` is where the adapter may write files for this session
    * `:env` identifies the session to the `joseph` command line
    * `:cli` is the path of the `joseph` command as the agent sees it
    * `:instructions` is text to add to the agent's system prompt
    * `:role` is the session's role as an MCP caller. An adapter must give
      a `:coordinator` no tools except Joseph's own
  """
  @type context :: %{
          cwd: String.t(),
          trust_dir: String.t(),
          runtime_dir: String.t(),
          env: %{String.t() => String.t()},
          cli: String.t(),
          instructions: String.t(),
          role: :coordinator | :worker | :ops
        }

  @doc "Launches the agent, with `brief` as its first message if given."
  @callback start(Session.t(), brief :: String.t() | nil, context()) ::
              {:ok, native_session_id :: String.t()} | {:error, term()}

  @doc """
  Brings back a session whose process has gone, using the session's
  `native_session_id`, with `input` as its next message if given.
  """
  @callback resume(Session.t(), input :: String.t() | nil, context()) :: :ok | {:error, term()}

  @doc "Delivers the next queued message to a live agent that is waiting for one."
  @callback send(Session.t(), input :: String.t()) :: :ok | {:error, term()}

  @doc """
  Gives a message to an agent that is in the middle of a turn, to be read
  at its next step. Only an adapter whose `capabilities/0` has
  `mid_turn_input: true` is asked to; any other keeps the message queued
  until the turn ends.

  `{:hold, reason}` means the agent cannot take it at this moment, because
  it is showing a dialog, for example. Nothing was given to it, the
  message stays queued and the server tries again. The adapter must be
  sure of that: text that reaches a dialog can answer it.
  """
  @callback interject(Session.t(), input :: String.t()) ::
              :ok | {:hold, reason :: atom()} | {:error, term()}

  @optional_callbacks interject: 2

  @doc "Pauses the current turn."
  @callback interrupt(Session.t()) :: :ok | {:error, term()}

  @doc "Ends the agent's process. Stopping one that has gone is not an error."
  @callback stop(Session.t()) :: :ok

  @callback status(Session.t()) :: :running | :idle | :waiting_input | :exited

  @callback capabilities() :: %{
              required(:mcp) => boolean(),
              required(:resume) => boolean(),
              required(:structured_output) => boolean(),
              optional(:mid_turn_input) => boolean()
            }

  @doc "The adapter registered for a harness name."
  def fetch(nil), do: :error

  def fetch(name) when is_binary(name) do
    :joseph |> Application.get_env(:harnesses, %{}) |> Map.fetch(name)
  end

  @doc "Whether `adapter` can give its agent a message in the middle of a turn."
  def mid_turn_input?(adapter), do: Map.get(adapter.capabilities(), :mid_turn_input, false)

  @doc """
  The first message for an agent that starts with no brief, or `nil`. The
  coordinator gets one from the server.
  """
  def opening(%Session{kind: "coordinator"}), do: Joseph.Coordinator.opening()
  def opening(%Session{}), do: nil

  @doc "Builds the launch context for a session."
  @spec context(Session.t()) :: context()
  def context(%Session{} = session) do
    env =
      for {key, value} <-
            [
              {"JOSEPH_MCP_TOKEN", MCP.token(session.id)},
              {"JOSEPH_MCP_SOCKET", MCP.socket_path()}
            ] ++ files_env(session),
          value != nil,
          into: %{},
          do: {key, value}

    {cwd, trust_dir} = working_dir(session)

    %{
      cwd: cwd,
      trust_dir: trust_dir,
      runtime_dir: Paths.session_dir(:runtime, session.id),
      env: env,
      cli: Application.fetch_env!(:joseph, :cli),
      instructions: instructions(session),
      role: MCP.role(session)
    }
  end

  # A session works in its workspace. One without a workspace gets a
  # directory of its own under the scratch location.
  defp working_dir(%Session{} = session) do
    case Workspaces.get(session.workspace_id) do
      %Workspace{type: "repo", path: path, repo: repo} ->
        {path, Workspaces.repo_path(repo) || Paths.get(:workspaces)}

      %Workspace{type: "scratch", path: path} ->
        File.mkdir_p!(path)
        {path, Paths.get(:scratch)}

      _ ->
        {Paths.session_dir(:scratch, session.id), Paths.get(:scratch)}
    end
  end

  # A session that can write files has a files area. The coordinator
  # cannot, so it has none.
  defp files_env(%Session{kind: "coordinator"}), do: []

  defp files_env(%Session{id: id}) do
    [{"JOSEPH_FILES_DIR", Joseph.Files.dir(id)}, {"JOSEPH_FILES_URL", Joseph.Files.url(id)}]
  end

  defp instructions(%Session{kind: "coordinator"}), do: Joseph.Coordinator.instructions()

  defp instructions(%Session{} = session) do
    """
    You are running as a worker in Joseph, which delegates tasks to sessions like this one \
    and tracks them. Your first message is the brief for your task.

    Report through the joseph MCP tools:
    - report_progress when you reach a milestone or change approach.
    - request_input when you need an answer you cannot work out yourself. Then stop and wait; \
    the reply arrives as your next message.
    - complete_task when the work is done, with the outcome, what changed, any artefacts and \
    anything that needs attention.
    - fail_task if you cannot finish, with the reason.

    More messages can reach you while you work. Each is part of your task: deal with it before \
    you finish, and cover it in your summary. If complete_task answers that the task is not \
    completed, it is because messages arrived that you may not have read. The answer holds \
    them. Deal with them and call complete_task again.

    You can show the user files: an image, a screenshot, a report, a web page to preview, \
    something to download. Copy the file into your files folder:

        #{Joseph.Files.dir(session.id)}

    The user's browser can then open it at this address followed by the file's name:

        #{Joseph.Files.url(session.id)}/

    For example, preview.html in that folder is at #{Joseph.Files.url(session.id, "preview.html")}. \
    A folder inside it works the same way. Whenever you put a file there, print its full \
    address in your reply, and give it in report_progress or among the artefacts of \
    complete_task, so that it can be passed on to the user. The same folder and address are \
    in the JOSEPH_FILES_DIR and JOSEPH_FILES_URL environment variables. The address only answers a \
    browser the user has logged in, so you cannot fetch it yourself to check it; check the \
    file in the folder. Put only what is meant to be seen there.

    Always end a task with complete_task or fail_task. Nobody reads your terminal output \
    unless they choose to attach.
    """
  end
end
