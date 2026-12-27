defmodule JosephWeb.PermissionView do
  @moduledoc """
  What a permission request says, worked out from the tool's name and
  input so that a person can read it. The request's card and the task's log
  (both `JosephWeb.PermissionComponents`) and the push
  notification all take their words from here, and all of it is pure. The
  notification's words (`notice/2`), which leave the server, are the
  server's own: a label Joseph chose for the tool, and nothing from the
  request.

  `build/1` gives the tool's display name and a list of rows. A row is one of

    * `{:code, label, text}`: a command or other text to read as written
    * `{:patch, label, text}`: a patch, drawn with added and removed lines
    * `{:diff, label, lines}`: an edit, `lines` being `{:eq | :del | :ins | :gap, text}`
    * `{:text, label, text}`: a value of one line
    * `{:prose, label, text}`: the agent's own words about what it asks for
    * `{:path, label, path}`: a file or folder
    * `{:link, label, url}`: an address
    * `{:list, label, items}`: a short list of words
    * `{:meta, label, value}`: a small fact such as a timeout, shown as a chip

  Known tools (Bash and its Codex names, Edit, MultiEdit, Write, Read,
  TodoWrite, `apply_patch`) and Copilot's prompts get a layout of their own. Anything else is laid out generically from the shape of its
  values, with nothing printed as JSON except what lies deeper than
  `@max_depth` levels. The input as a whole may be a string that holds JSON
  and is then read. A string inside it is never read as anything else: it
  is what the tool gets.

  A field with no layout of its own has its key for a label, as the agent
  wrote it (`field/1`), and its value keeps its type: `true` is not
  `"true"`. Labels that start with a capital letter are the server's own.

  What a person approves is what they were shown, so every field of the
  input is in a row: text to its last blank line, a list to its last item,
  an empty value as "empty", and a field a layout has no place for as a row
  of its own. Only unchanged lines in the middle of an edit are left out,
  and a `:gap` says how many. When the request itself is short of something,
  `build/3` puts that in `notes`, which stay few and short: a warning on
  every request is one that nobody reads.
  """

  @max_depth 3
  @max_diff_lines 400
  @context 2

  @shell_tools ~w(Bash bash shell local_shell exec_command container.exec shell_command)
  @patch_tools ~w(apply_patch ApplyPatch)

  # Keys whose value is a command, a pattern or other text where every
  # character counts.
  @code_keys ~w(command cmd script code content new_source source sql query_sql stdin
                pattern regex old_string new_string patch diff body)
  @path_keys ~w(file_path notebook_path path paths dir directory cwd target file filename
                workdir working_directory folder root)
  # Where a tool is told which folder to work in.
  @folder_keys ~w(cwd workdir working_directory)
  @first ~w(command cmd message url query pattern file_path notebook_path path description
            prompt subagent_type)

  # The fields of a request that say how to read its input.
  @about ~w(screen cwd partial whole requested requested_cwd evaluated copilot_request connector
            connector_server connector_unsure own_rule)

  @doc "The fields of a `permission_requested` event's payload that `build/1` reads."
  def fields, do: ~w(tool_name tool_input) ++ @about

  @doc "`build/3` for a request: a map with `fields/0`, their names as strings."
  def build(%{} = request) do
    opts = for key <- @about, value = request[key], do: {String.to_existing_atom(key), value}
    build(request["tool_name"], request["tool_input"], opts)
  end

  @doc """
  The tool as a person reads it and what it is for: `%{tool: "git", via:
  "server", title?: false, rows: [...]}`. `via` is the MCP server of an MCP
  tool. `title?` is true when `tool_name` is a sentence (Copilot's
  notification title, "Path permission needed") and not a tool's name.

  `notes` says in words what the request does not show. The options are the
  request's other fields:

    * `:cwd`: the folder it happens in, shown with a command, a patch or a
      path that depends on it, and not with an MCP tool, whose server has a
      folder of its own. Copilot's (`:screen`) is labelled as the session's,
      since an earlier command may have moved its shell to another
    * `:screen`: true for a prompt on the agent's own screen (Copilot's),
      whose request may hold no more than the prompt's title, and
      `:copilot_request` with the `"kind"` of prompt it is
    * `:partial`, `:whole`, `:requested`, `:requested_cwd` and `:evaluated`:
      how OpenCode's plugin came by the command (`priv/opencode/plugin.js`)
    * `:connector`: what the policy calls the MCP server, for a tool of a
      connector (`Joseph.Policy.connector/2`). The server puts it in the
      request, and it is shown as `via` in place of the server's name.
      `:connector_server` is that name, and what follows it in `tool_name`
      is shown whole, since the label no longer shows the rest
    * `:connector_unsure`: true for a tool that goes by a connector's name
      while its server is another one or is not known
    * `:own_rule`: true for a request that comes from Claude Code's own
      permission rules and not from the gate on connectors
  """
  def build(tool_name, input, opts \\ []) do
    {tool, via} = names(tool_name)

    {tool, via} =
      if is_binary(opts[:connector]) and via,
        do: {connector_tool(tool_name, opts[:connector_server]) || tool, opts[:connector]},
        else: {tool, via}

    input = normalise(input)
    folder = if is_binary(opts[:cwd]) and opts[:cwd] != "" and is_nil(via), do: opts[:cwd]
    rows = rows(tool_name, input)

    # A folder the tool was told as well is said once when it is the same.
    rows =
      if folder && folder_matters?(rows) do
        others = Map.reject(input, fn {key, value} -> key in @folder_keys and value == folder end)
        label = if opts[:screen], do: "Session directory", else: "Directory"
        [{:path, label, folder}] ++ folder_before(opts) ++ rows(tool_name, others)
      else
        rows
      end

    %{
      tool: tool,
      via: via,
      title?: title?(tool_name),
      rows: beside_command(rows, opts),
      notes: (tool_name |> notes(input, Map.new(opts)) |> List.wrap()) ++ connector_notes(opts)
    }
  end

  # What follows the server in the tool's name. A request from before the
  # server's name was kept has none.
  defp connector_tool(tool_name, server) when is_binary(server) do
    prefix = "mcp__#{server}__"

    if String.starts_with?(tool_name, prefix) and tool_name != prefix,
      do: String.replace_prefix(tool_name, prefix, "")
  end

  defp connector_tool(_tool_name, _server), do: nil

  defp connector_notes(opts) do
    [
      opts[:connector_unsure] &&
        "This tool goes by the name of one of your connectors, but it isn't certain that it belongs to it.",
      opts[:own_rule] &&
        "Claude Code's own rules ask about this call. If you have just allowed it, this is a second request for the same call."
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp title?(name), do: is_binary(name) and String.contains?(String.trim(name), " ")

  # The folder the agent asked for, when it will run in another.
  defp folder_before(opts) do
    if is_binary(opts[:requested_cwd]),
      do: [{:path, "Directory before the change", opts[:requested_cwd]}],
      else: []
  end

  # What the agent asked for and what OpenCode checked, straight after the
  # command they belong to.
  defp beside_command(rows, opts) do
    asked = if is_binary(opts[:requested]), do: [{:code, "The agent asked for", opts[:requested]}]

    checked =
      case opts[:evaluated] do
        [_ | _] = parts -> [{:code, "OpenCode checked", Enum.map_join(parts, "\n", &to_string/1)}]
        _ -> nil
      end

    {command, rest} = Enum.split_while(rows, &(not match?({:code, "Command", _}, &1)))
    {own, rest} = Enum.split(rest, 1)
    command ++ own ++ (asked || []) ++ (checked || []) ++ rest
  end

  defp folder_matters?(rows) do
    Enum.any?(rows, fn
      {:code, label, _} -> label in ["Command", "command", "cmd"]
      {:patch, _, _} -> true
      {:path, _, path} -> relative?(path)
      {:list, label, paths} when label in ["path", "paths"] -> Enum.any?(paths, &relative?/1)
      _ -> false
    end)
  end

  defp relative?(path), do: not String.starts_with?(path, ["/", "~"])

  # At most one of these holds for a request, but for a changed folder, which
  # is said as well.
  defp notes(tool, input, %{whole: true, requested_cwd: _} = opts) do
    List.wrap(notes(tool, input, Map.delete(opts, :requested_cwd))) ++
      [
        "The directory was changed after the agent asked for the command. “Directory” is where it will run."
      ]
  end

  defp notes(_tool, _input, %{partial: true}),
    do:
      "The agent gave only the separate commands here, one to a line. What joins them, such as pipes, conditions and redirections, may be missing. The agent's terminal has the whole command."

  defp notes(_tool, _input, %{whole: true, requested: _}),
    do: "The command was changed after the agent asked for it. “Command” is what will run."

  defp notes(_tool, _input, %{whole: true, evaluated: _}),
    do: "“Command” is what will run. OpenCode is asking about a different one."

  defp notes("shell", %{"command" => command}, %{evaluated: _}) when is_binary(command),
    do:
      "What will run may differ from “Command”. “OpenCode checked” has the parts that OpenCode is asking about."

  # OpenCode's plugin says how it came by a command since it can tell. One
  # that was started earlier says nothing, and may have only parts of it.
  defp notes("shell", %{"command" => command}, opts)
       when is_binary(command) and not is_map_key(opts, :whole),
       do: "This may not be the whole command. The agent's terminal has the command it asked for."

  # Copilot names the path in a path prompt's message, so there is nothing
  # to add.
  defp notes(title, input, %{screen: true} = opts) do
    kind = with %{"kind" => kind} <- opts[:copilot_request], do: kind
    asked = Enum.map_join([title, input["message"]], " ", &if(is_binary(&1), do: &1, else: ""))

    cond do
      is_binary(input["command"]) or kind == "path" or asked =~ ~r/\bpath permission\b/i ->
        nil

      kind == "commands" or asked =~ ~r/\b(shell|command)\b/i ->
        "The agent didn't say which command it wants to run, so look at its terminal before you answer."

      true ->
        "This is all the agent said about its prompt, so look at its terminal before you answer."
    end
  end

  defp notes(_tool, _input, _opts), do: nil

  @doc """
  The body of a notification for a permission request, which leaves the
  server and shows on a locked screen: a sentence such as "It wants to
  run a shell command." Every word of it is the server's own. A tool or
  action Joseph knows (Claude Code's, Codex's and OpenCode's built-in
  ones, and Joseph's own MCP tools) has a label of its own in `@labels`;
  anything else, an MCP server's tool among them, is "a tool". A request
  for a prompt on the agent's screen (`screen?`, which is Copilot's) is
  "It is waiting at a permission prompt.", since Copilot names it with a
  title that it writes itself.

  Nothing of the request but its exact tool name is read, and that only
  to look it up: no field name, no value, no part of an MCP tool's name
  and no title, any of which can hold a secret. The decision card and the
  task's log, on the user's own pages, show the request in full.
  """
  def notice(tool_name, screen? \\ false)

  def notice(_tool_name, true), do: "It is waiting at a permission prompt."
  def notice(tool_name, _screen?), do: "It wants to " <> tool_label(tool_name) <> "."

  @shell_label "run a shell command"

  # What each built-in tool or action is for, completing "It wants to".
  # Claude Code's names, Codex's, and OpenCode's permission actions.
  @labels Map.new(@shell_tools, &{&1, @shell_label})
          |> Map.merge(Map.new(@patch_tools ++ ~w(patch), &{&1, "apply a patch"}))
          |> Map.merge(%{
            "BashOutput" => "read a background command's output",
            "KillShell" => "stop a background command",
            "KillBash" => "stop a background command",
            "Edit" => "edit a file",
            "MultiEdit" => "edit a file",
            "edit" => "edit a file",
            "Write" => "write a file",
            "write" => "write a file",
            "Read" => "read a file",
            "read" => "read a file",
            "NotebookEdit" => "edit a notebook",
            "NotebookRead" => "read a notebook",
            "WebFetch" => "fetch a web page",
            "webfetch" => "fetch a web page",
            "WebSearch" => "search the web",
            "websearch" => "search the web",
            "codesearch" => "search for code",
            "TodoWrite" => "update its to-do list",
            "todowrite" => "update its to-do list",
            "todoread" => "read its to-do list",
            "Glob" => "find files",
            "glob" => "find files",
            "Grep" => "search in files",
            "grep" => "search in files",
            "LS" => "list a folder",
            "list" => "list a folder",
            "Task" => "start a subagent",
            "Agent" => "start a subagent",
            "task" => "start a subagent",
            "Skill" => "use a skill",
            "skill" => "use a skill",
            "SlashCommand" => "run a slash command",
            "ExitPlanMode" => "leave plan mode",
            "lsp" => "use a language server",
            "external_directory" => "reach a folder outside its workspace",
            "doom_loop" => "repeat a tool call it has already made several times"
          })

  @doc """
  What a tool or action is for, in the server's own words, completing "It
  wants to": "run a shell command", "use Joseph's report_progress tool",
  and "use a tool" for any name it does not know.
  """
  def tool_label(tool_name) when is_binary(tool_name) do
    case @labels do
      %{^tool_name => label} -> label
      _ -> joseph_tool_label(tool_name)
    end
  end

  def tool_label(_other), do: "use a tool"

  # Joseph's own MCP tools, as Claude Code and Codex (`mcp__joseph__`) and
  # OpenCode (`joseph_`) name them. The name shown is the one from Joseph's
  # own list, matched whole.
  defp joseph_tool_label(tool_name) do
    tool =
      case tool_name do
        "mcp__joseph__" <> tool -> tool
        "joseph_" <> tool -> tool
        _ -> nil
      end

    if tool && tool in joseph_tools(),
      do: "use Joseph's #{tool} tool",
      else: "use a tool"
  end

  defp joseph_tools do
    [:coordinator, :worker, :ops] |> Enum.flat_map(&Joseph.MCP.Tools.names/1) |> Enum.uniq()
  end

  @doc """
  `text` cut to `max` characters, with `…` where it was cut, and `""`
  for a `max` below 1. A cut never
  leaves part of one of the scanner's markers (`[redacted]`, `[private
  key redacted]`), which would read as a value.
  """
  def cut(text, max) when is_integer(max) and max >= 1 do
    if String.length(text) <= max do
      text
    else
      text |> String.slice(0, max - 1) |> drop_part_marker() |> Kernel.<>("…")
    end
  end

  def cut(_text, max) when is_integer(max), do: ""

  # A marker holds no `[` but its first, so a part of one at the end
  # starts at the last `[`.
  defp drop_part_marker(text) do
    case :binary.matches(text, "[") |> List.last() do
      nil ->
        text

      {at, _length} ->
        tail = binary_part(text, at, byte_size(text) - at)

        if Enum.any?(
             Joseph.Secrets.Scanner.markers(),
             &(&1 != tail and String.starts_with?(&1, tail))
           ),
           do: binary_part(text, 0, at),
           else: text
    end
  end

  @doc "A tool's name for display, and its MCP server."
  def names(name) when is_binary(name) do
    case String.split(name, "__") do
      ["mcp", server, tool] ->
        {tool, server}

      ["mcp", _ | _] = parts ->
        {List.last(parts), parts |> tl() |> Enum.drop(-1) |> Enum.join("__")}

      _ ->
        {name, nil}
    end
  end

  def names(_other), do: {"a tool", nil}

  # ---- the input -----------------------------------------------------

  defp normalise(nil), do: %{}
  defp normalise(input) when is_map(input), do: stringify(input)

  defp normalise(input) when is_binary(input) do
    case decode(input) do
      %{} = map -> map
      _other -> %{"input" => input}
    end
  end

  defp normalise(input) when is_list(input), do: %{"input" => input}
  defp normalise(input), do: %{"input" => inspect(input)}

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  # A string that holds a JSON object or array, however many times it was
  # encoded.
  defp decode(string, depth \\ 0)

  defp decode(string, depth) when is_binary(string) and depth < 3 do
    trimmed = String.trim(string)

    with true <- String.starts_with?(trimmed, ["{", "[", "\""]),
         {:ok, value} <- Jason.decode(trimmed) do
      if is_binary(value), do: decode(value, depth + 1), else: value
    else
      _ -> string
    end
  end

  defp decode(other, _depth), do: other

  # ---- known tools ---------------------------------------------------

  defp rows(name, input) when name in @shell_tools, do: shell(input)
  defp rows(name, input) when name in @patch_tools, do: patch(input)

  defp rows("Edit", %{"old_string" => old, "new_string" => new} = input)
       when is_binary(old) and is_binary(new) do
    {file, input} = file(input)
    file ++ [diff("Change", old, new)] ++ generic(Map.drop(input, ~w(old_string new_string)))
  end

  defp rows("MultiEdit", %{"edits" => [_ | _] = edits} = input) do
    changes =
      edits
      |> Enum.with_index(1)
      |> Enum.flat_map(fn
        {%{"old_string" => old, "new_string" => new} = edit, n}
        when is_binary(old) and is_binary(new) ->
          rest = Map.drop(edit, ~w(old_string new_string))
          [diff("Change #{n}", old, new)] ++ generic(rest, "edits[#{n - 1}]")

        {other, n} ->
          value_rows("edits[#{n - 1}]", "edits", other, 1)
      end)

    {file, input} = file(input)
    file ++ changes ++ generic(Map.delete(input, "edits"))
  end

  defp rows("TodoWrite", %{"todos" => [_ | _] = todos} = input) do
    if Enum.all?(todos, &todo?/1) do
      items = Enum.map(todos, &"#{todo_mark(&1["status"])} #{&1["content"]}#{todo_doing(&1)}")
      [{:list, "Tasks", items}] ++ generic(Map.delete(input, "todos"))
    else
      generic(input)
    end
  end

  defp rows(name, %{"content" => content} = input)
       when name in ["Write", "write"] and is_binary(content) and content != "" do
    {file, input} = file(input)
    file ++ [{:code, "Content", content}] ++ generic(Map.delete(input, "content"))
  end

  defp rows(name, input) when name in ~w(Read Write Edit MultiEdit) do
    {file, input} = file(input)
    file ++ generic(input)
  end

  # A prompt on the agent's screen, whose input the server put together.
  defp rows(name, input) do
    if title?(name) do
      known =
        for {kind, label, key} <- [
              {:code, "Command", "command"},
              {:text, "Message", "message"},
              {:path, "Target", "target"}
            ],
            is_binary(input[key]) and input[key] != "",
            do: {{kind, label, input[key]}, key}

      Enum.map(known, &elem(&1, 0)) ++ generic(Map.drop(input, Enum.map(known, &elem(&1, 1))))
    else
      generic(input)
    end
  end

  # A to-do item with nothing in it that the list would leave out.
  defp todo?(%{"content" => content} = todo) when is_binary(content) do
    Map.keys(todo) -- ~w(content status activeForm) == [] and not lines?(content) and
      todo["status"] in [nil, "pending", "in_progress", "completed"] and
      (is_nil(todo["activeForm"]) or
         (is_binary(todo["activeForm"]) and not lines?(todo["activeForm"])))
  end

  defp todo?(_other), do: false

  defp todo_mark("completed"), do: "[x]"
  defp todo_mark("in_progress"), do: "[~]"
  defp todo_mark(_status), do: "[ ]"

  defp todo_doing(%{"activeForm" => doing}) when is_binary(doing), do: " (#{doing})"
  defp todo_doing(_todo), do: ""

  # The file an edit is about, and the input without it. A value that is no
  # path stays in the input, to be shown as whatever it is.
  defp file(%{"file_path" => path} = input) when is_binary(path) and path != "",
    do: {[{:path, "File", path}], Map.delete(input, "file_path")}

  defp file(input), do: {[], input}

  # The fields a command's layout does not read stay in the input and are
  # laid out generically, whatever they hold.
  defp shell(input) do
    {command, input} = take_command(input)

    {about, input} =
      case input do
        %{"description" => text} when is_binary(text) and text != "" ->
          {[{:prose, "Description", text}], Map.delete(input, "description")}

        _ ->
          {[], input}
      end

    {timeout, input} =
      case input do
        %{"timeout" => ms} when is_integer(ms) -> {timeout(ms), Map.delete(input, "timeout")}
        _ -> {[], input}
      end

    {background, input} =
      case input do
        %{"run_in_background" => in_background} when is_boolean(in_background) ->
          {[{:meta, "Runs in the background", yes_no(in_background)}],
           Map.delete(input, "run_in_background")}

        _ ->
          {[], input}
      end

    command ++ about ++ timeout ++ background ++ generic(input)
  end

  defp take_command(input) do
    Enum.find_value(["command", "cmd"], {[], input}, fn key ->
      case command_rows("Command", input[key]) do
        nil -> nil
        rows -> {rows, Map.delete(input, key)}
      end
    end)
  end

  @shells ~w(sh bash zsh dash ash ksh fish)

  # A Codex command is a list of arguments, often `["bash", "-lc", script]`.
  # The script is shown as a script, and the shell that runs it beside it.
  # Any other program that takes `-c` (python, ssh) is part of the command.
  defp command_rows(label, [shell, flag, script])
       when is_binary(shell) and is_binary(script) and flag in ["-c", "-lc", "-ic", "-lic"] do
    if Path.basename(shell) in @shells and script != "",
      do: [{:code, label, script}, {:meta, "Shell", "#{shell} #{flag}"}],
      else: [{:code, label, Enum.map_join([shell, flag, script], " ", &quote_arg/1)}]
  end

  defp command_rows(label, [_ | _] = list) do
    if Enum.all?(list, &is_binary/1),
      do: [{:code, label, Enum.map_join(list, " ", &quote_arg/1)}]
  end

  defp command_rows(label, command) when is_binary(command) and command != "",
    do: [{:code, label, command}]

  defp command_rows(_label, _other), do: nil

  defp quote_arg(arg) do
    if arg != "" and Regex.match?(~r/\A[\w@%+=:,.\/-]+\z/, arg),
      do: arg,
      else: "'" <> String.replace(arg, "'", "'\\''") <> "'"
  end

  # Claude Code's timeout is in milliseconds.
  defp timeout(ms) when ms >= 1000 and rem(ms, 1000) == 0 do
    [{:meta, "Timeout", seconds(div(ms, 1000))}]
  end

  defp timeout(ms), do: [{:meta, "Timeout", "#{ms} ms"}]

  defp seconds(s) when s >= 3600 and rem(s, 3600) == 0, do: "#{div(s, 3600)} h"
  defp seconds(s) when s >= 60 and rem(s, 60) == 0, do: "#{div(s, 60)} min"
  defp seconds(s), do: "#{s} s"

  defp yes_no(true), do: "yes"
  defp yes_no(false), do: "no"

  # Only the field the patch was found in is taken: a second one is shown too.
  defp patch(input) do
    Enum.find_value(["input", "patch", "command", "diff"], generic(input), fn key ->
      case input[key] do
        text when is_binary(text) and text != "" ->
          [{:patch, "Patch", text}] ++ generic(Map.delete(input, key))

        ["apply_patch", text] when is_binary(text) and text != "" ->
          [{:patch, "Patch", text}] ++ generic(Map.delete(input, key))

        [_ | _] = list ->
          if rows = command_rows("Command", list), do: rows ++ generic(Map.delete(input, key))

        _ ->
          nil
      end
    end)
  end

  # ---- anything else -------------------------------------------------

  # A row for each field, `under` being the field that holds them.
  defp generic(input, under \\ nil, depth \\ 0) do
    input
    |> Enum.sort_by(fn {key, _value} -> {first_rank(key), key} end)
    |> Enum.flat_map(fn {key, value} ->
      label = if under, do: "#{under}.#{field(key)}", else: field(key)
      value_rows(label, key, value, depth)
    end)
  end

  defp first_rank(key) do
    case Enum.find_index(@first, &(&1 == key)) do
      nil -> length(@first)
      index -> index
    end
  end

  # A key as the agent wrote it. One that is more than a plain word is in
  # quotes, so that no two keys look the same, and none like a label of the
  # server's own or like the path to a field inside another.
  defp field(key) do
    if key =~ ~r/\A[a-z_][A-Za-z0-9_-]*\z/, do: key, else: Jason.encode!(key)
  end

  # Empty and small values are chips, so that they differ from a text of
  # the same letters.
  defp value_rows(label, _key, value, _depth)
       when is_nil(value) or is_boolean(value) or is_number(value),
       do: [{:meta, label, Jason.encode!(value)}]

  defp value_rows(label, key, value, _depth) when is_binary(value),
    do: string_row(label, key, value)

  defp value_rows(label, _key, [], _depth), do: [{:meta, label, "empty list"}]

  defp value_rows(label, key, list, depth) when is_list(list) do
    cond do
      Enum.all?(list, &(is_binary(&1) and not typed?(&1) and not lines?(&1))) ->
        [{:list, label, list}]

      # Written as JSON, 1 differs from "1".
      Enum.all?(list, &(not is_map(&1) and not is_list(&1) and not lines?(&1))) ->
        [{:list, label, Enum.map(list, &Jason.encode!/1)}]

      true ->
        list
        |> Enum.with_index()
        |> Enum.flat_map(fn {item, n} -> value_rows("#{label}[#{n}]", key, item, depth + 1) end)
    end
  end

  defp value_rows(label, _key, map, _depth) when map == %{}, do: [{:meta, label, "empty object"}]

  defp value_rows(label, _key, %{} = map, depth) when depth < @max_depth,
    do: map |> stringify() |> generic(label, depth + 1)

  # Only what lies deeper than a person will read as fields. The label says
  # that it is an object, because a text can hold the same letters.
  defp value_rows(label, _key, deep, _depth),
    do: [{:code, "#{label} (object)", Jason.encode!(deep, pretty: true)}]

  defp lines?(value), do: is_binary(value) and String.contains?(value, "\n")

  # Whether a text would be read as a number, as true, false or null, as a
  # text in quotes or as nothing.
  defp typed?(text) do
    text == "" or String.starts_with?(text, "\"") or
      match?({:ok, value} when not is_map(value) and not is_list(value), Jason.decode(text))
  end

  defp string_row(label, key, value) do
    cond do
      value == "" -> [{:meta, label, "empty text"}]
      key in @path_keys and not lines?(value) -> [{:path, label, value}]
      url?(value) -> [{:link, label, value}]
      key in @code_keys or lines?(value) -> [{code_kind(value), label, value}]
      typed?(value) -> [{:text, "#{label} (text)", value}]
      true -> [{:text, label, value}]
    end
  end

  defp code_kind(value) do
    if String.starts_with?(value, ["*** Begin Patch", "diff --git", "@@ ", "--- "]),
      do: :patch,
      else: :code
  end

  defp url?(value) do
    Regex.match?(~r/\Ahttps?:\/\/[^\s]+\z/i, value)
  end

  # ---- diffs ---------------------------------------------------------

  defp diff(label, old, new) do
    old_lines = String.split(old, "\n")
    new_lines = String.split(new, "\n")

    lines =
      if length(old_lines) > @max_diff_lines or length(new_lines) > @max_diff_lines do
        Enum.map(old_lines, &{:del, &1}) ++ Enum.map(new_lines, &{:ins, &1})
      else
        old_lines
        |> List.myers_difference(new_lines)
        |> Enum.flat_map(fn {op, items} ->
          case op do
            :eq -> trim_equal(items)
            :del -> Enum.map(items, &{:del, &1})
            :ins -> Enum.map(items, &{:ins, &1})
          end
        end)
      end

    {:diff, label, lines}
  end

  # A long run of unchanged lines keeps its ends and says how many it
  # hides. A line where a secret was taken out always stays, because the
  # panel says that something was.
  defp trim_equal(items) when length(items) > 2 * @context + 2 do
    last = length(items) - @context

    items
    |> Enum.with_index()
    |> Enum.chunk_by(fn {line, n} -> n < @context or n >= last or masked?(line) end)
    |> Enum.flat_map(fn [{line, n} | _] = run ->
      if n < @context or n >= last or masked?(line) or length(run) <= 2,
        do: Enum.map(run, &{:eq, elem(&1, 0)}),
        else: [{:gap, "… #{length(run)} unchanged lines"}]
    end)
  end

  defp trim_equal(items), do: Enum.map(items, &{:eq, &1})

  defp masked?(line), do: String.contains?(line, Joseph.Secrets.Scanner.markers())
end
