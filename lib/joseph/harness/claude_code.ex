defmodule Joseph.Harness.ClaudeCode do
  @moduledoc """
  Runs Claude Code in tmux.

  Each session gets two files in its runtime directory: an MCP
  configuration that points Claude Code at `joseph mcp`, and a settings
  file whose hooks call `joseph signal` at turn boundaries. The server
  chooses the Claude Code session ID at launch and stores it as the native
  session ID, which is what `--resume` takes later.

  Claude Code asks whether it may trust a directory it has not seen before,
  and waits at that prompt without running any hook. It treats a directory
  as trusted when one of its parents is, so before each launch the adapter
  marks the directory that holds the task working directories as trusted
  (see `Joseph.Harness.ClaudeCode.Trust`).

  Agents run in Claude Code's `auto` permission mode, in which a classifier
  decides each action and the agent is not asked. Whatever does reach a
  permission prompt goes to the server through a `PermissionRequest` hook
  that runs `joseph permission`, which waits for
  `Joseph.Sessions.answer_permission/4`. When there is no decision the
  prompt stays in the terminal.

  A message for an agent in the middle of a turn is typed into its prompt
  straight away (`interject/2`), and Claude Code gives it to the agent at
  its next step. It is held back while the screen shows anything but the
  empty prompt (see `Joseph.Harness.ClaudeCode.Screen`).

  A coordinator is launched with `--tools ""` and `--strict-mcp-config`,
  which leave it Joseph's MCP tools and nothing else.

  A session's `model` and `effort` are passed as `--model` and `--effort`,
  at launch and again at each resume. Without them Claude Code uses its
  own settings. Claude Code ignores an effort level it does not know and
  only fails on an unknown model once it is running, so both are checked
  against `options/0` before a session is created.

  The conversation can be read back (`transcript/2`) from the transcript
  Claude Code keeps, which is found by the session ID (see
  `Joseph.Harness.ClaudeCode.Transcript`), and the terminal as it stands
  from tmux (`screen/1`).

  What is in use is read back at the end of each turn: the effort from
  the `Stop` hook, which gives it, and the model from the last reply in
  the transcript the hook names. Neither is documented as stable, so a
  value that cannot be read is left unknown.

  Configuration, under `config :joseph, Joseph.Harness.ClaudeCode`:

    * `:models` are the model names a session may ask for (default
      `fable`, `opus`, `sonnet` and `haiku`). A full model name beginning
      `claude-` is always allowed.
    * `:efforts` are the effort levels a session may ask for (default
      `low`, `medium`, `high`, `xhigh` and `max`).

    * `:command` is the Claude Code command (default `claude`).
    * `:permission_mode` is the permission mode (default `auto`). `nil`
      leaves it to Claude Code's own settings.
    * `:args` are extra arguments added to every launch.
    * `:trust`, set to `false`, leaves Claude Code's trust prompt alone.
    * `:config_file` is Claude Code's state file, when it is not in the
      usual place.
    * `:projects_dir` is the folder Claude Code keeps its transcripts
      under, when it is not `projects` in `CLAUDE_CONFIG_DIR` or in
      `.claude` in the home directory.
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  alias Joseph.Harness.ClaudeCode.{Screen, Transcript, Trust}
  alias Joseph.Harness.Tmux
  alias Joseph.Paths

  # Claude Code hook events and the signal each one sends.
  @hooks %{
    "SessionStart" => "ready",
    "UserPromptSubmit" => "turn_started",
    "Stop" => "turn_ended",
    "Notification" => "notification"
  }

  @impl true
  def start(session, brief, context) do
    native_id = Ecto.UUID.generate()

    with :ok <- launch(session, ["--session-id", native_id], brief, context) do
      {:ok, native_id}
    end
  end

  @impl true
  def resume(%{native_session_id: native_id} = session, input, context)
      when is_binary(native_id) do
    launch(session, ["--resume", native_id], input, context)
  end

  def resume(_session, _input, _context), do: {:error, :no_native_session_id}

  @impl true
  def send(session, input) do
    Tmux.submit(session, input, Paths.session_dir(:runtime, session.id))
  end

  # Claude Code takes a message typed while it works and reads it at its
  # next step. The message is typed only when the prompt is on the screen
  # and empty; in a dialog the Enter that sends it would answer the dialog.
  @impl true
  def interject(session, input) do
    case Tmux.capture(session) do
      {:ok, screen} ->
        case Screen.state(screen) do
          :prompt -> send(session, input)
          other -> {:hold, other}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def interrupt(session), do: Tmux.send_key(session, "Escape")

  @impl true
  def stop(session), do: Tmux.kill(session)

  @impl true
  def status(session), do: if(Tmux.alive?(session), do: :running, else: :exited)

  @impl true
  def capabilities,
    do: %{mcp: true, resume: true, structured_output: false, mid_turn_input: true}

  @impl true
  def transcript(session, opts), do: Transcript.read(session, opts)

  # The screen is what a person attached to the terminal would see, which
  # is where a permission prompt or a question shows and the transcript
  # has nothing.
  @impl true
  def screen(session) do
    case Tmux.capture(session) do
      {:ok, screen} ->
        text =
          screen
          |> String.split("\n")
          |> Enum.map(&String.trim_trailing/1)
          |> Enum.join("\n")
          |> String.trim("\n")

        {:ok, %{text: text, state: Atom.to_string(Screen.state(screen))}}

      {:error, _reason} ->
        {:error, :gone}
    end
  end

  @models ~w(fable opus sonnet haiku)
  @efforts ~w(low medium high xhigh max)

  @impl true
  def options do
    config = Application.get_env(:joseph, __MODULE__, [])

    %{
      models: Keyword.get(config, :models, @models),
      model_pattern: ~r/\Aclaude-[a-z0-9][a-z0-9.-]*(\[1m\])?\z/,
      model_hint: "or a full model name beginning claude-",
      efforts: Keyword.get(config, :efforts, @efforts)
    }
  end

  @impl true
  def in_use(_session, data) do
    for {key, value} <- [
          model: transcript_model(data["transcript_path"]),
          effort: is_map(data["effort"]) && data["effort"]["level"]
        ],
        is_binary(value) and value != "",
        into: %{},
        do: {key, value}
  end

  # How much of the end of a transcript is searched for the last reply.
  @tail 256 * 1024

  # The model that wrote the last reply in a Claude Code transcript.
  defp transcript_model(path) when is_binary(path) do
    with ".jsonl" <- Path.extname(path),
         {:ok, %File.Stat{size: size}} <- File.stat(path),
         {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        case :file.pread(file, max(size - @tail, 0), @tail) do
          {:ok, tail} when is_binary(tail) -> last_model(tail)
          _ -> nil
        end
      after
        File.close(file)
      end
    else
      _ -> nil
    end
  end

  defp transcript_model(_path), do: nil

  defp last_model(tail) do
    tail
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value(fn line ->
      with true <- String.contains?(line, ~s("assistant")),
           {:ok, %{"type" => "assistant", "message" => %{"model" => model}} = entry} <-
             Jason.decode(line),
           true <- is_binary(model) and entry["isSidechain"] != true,
           # A reply Claude Code made up itself names no real model.
           false <- String.starts_with?(model, "<") do
        model
      else
        _ -> nil
      end
    end)
  end

  defp launch(session, session_args, prompt, context) do
    config = Application.get_env(:joseph, __MODULE__, [])
    mcp_file = write_json(context, "mcp.json", mcp_config(context))
    settings_file = write_json(context, "settings.json", settings(context))

    argv =
      [Keyword.get(config, :command, "claude")] ++
        session_args ++
        [
          "--mcp-config",
          mcp_file,
          "--settings",
          settings_file,
          "--append-system-prompt",
          context.instructions,
          # Reporting to Joseph never waits for a permission prompt.
          "--allowedTools",
          "mcp__joseph"
        ] ++
        role_args(context[:role]) ++
        flag("--model", Map.get(session, :model)) ++
        flag("--effort", Map.get(session, :effort)) ++
        permission_mode(Keyword.get(config, :permission_mode, "auto")) ++
        Keyword.get(config, :args, []) ++
        if(prompt, do: ["--", prompt], else: [])

    with :ok <- trust(config, context) do
      Tmux.start(session, argv, context.cwd, context.env)
    end
  end

  defp trust(config, context) do
    if Keyword.get(config, :trust, true) do
      Trust.ensure(context.trust_dir, Keyword.get(config, :config_file, Trust.config_file()))
    else
      :ok
    end
  end

  # The coordinator gets none of Claude Code's own tools, and no MCP
  # server but Joseph's, whatever the user has set up for themselves.
  defp role_args(:coordinator), do: ["--tools", "", "--strict-mcp-config"]
  defp role_args(_role), do: []

  defp flag(_name, nil), do: []
  defp flag(name, value), do: [name, value]

  defp permission_mode(nil), do: []
  defp permission_mode(mode), do: ["--permission-mode", mode]

  defp mcp_config(context) do
    %{mcpServers: %{joseph: %{command: context.cli, args: ["mcp"], env: context.env}}}
  end

  defp settings(context) do
    hooks =
      Map.new(@hooks, fn {event, signal} ->
        command = "#{shell_quote(context.cli)} signal #{signal}"
        {event, [%{hooks: [%{type: "command", command: command}]}]}
      end)

    %{hooks: Map.put(hooks, "PermissionRequest", [%{hooks: [permission_hook(context)]}])}
  end

  # The hook waits for a person, so it is allowed a little longer than the
  # server allows a request before giving up on it.
  defp permission_hook(context) do
    allowed = Application.get_env(:joseph, :permission_timeout, :timer.hours(24))

    %{
      type: "command",
      command: "#{shell_quote(context.cli)} permission",
      timeout: div(allowed, 1000) + 60
    }
  end

  # The files hold the session's token, so only the owner may read them.
  defp write_json(context, name, data) do
    path = Path.join(context.runtime_dir, name)
    File.write!(path, Jason.encode!(data, pretty: true))
    File.chmod!(path, 0o600)
    path
  end

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"
end
