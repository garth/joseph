defmodule JosephWeb.PermissionView do
  @moduledoc """
  What a permission request says, worked out from the tool's name and
  input so that a person can read it. The dialog
  (`JosephWeb.PermissionComponents`), the task's log and the push
  notification all take their words from here, and all of it is pure. The
  notification's words (`notice/2`), which leave the server, are the
  server's own: a label Joseph chose for the tool, and nothing from the
  request.

  `build/2` gives the tool's display name and a list of rows. A row is one of

    * `{:code, label, text}`: a command or other text to read as written
    * `{:patch, label, text}`: a patch, drawn with added and removed lines
    * `{:diff, label, lines}`: an edit, `lines` being `{:eq | :del | :ins | :gap, text}`
    * `{:text, label, text}`: prose
    * `{:path, label, path}`: a file or folder
    * `{:link, label, url}`: an address
    * `{:list, label, items}`: a short list of words
    * `{:meta, label, value}`: a small fact such as a timeout, shown as a chip

  Known tools (Bash and its Codex names, Edit, MultiEdit, Write, Read,
  NotebookEdit, WebFetch, TodoWrite, `apply_patch`, MCP tools) get a layout
  of their own. Anything else is laid out generically from the shape of its
  values, with nothing printed as JSON except what lies deeper than
  `@max_depth` levels. A string that is itself JSON, as an input that was
  encoded twice is, is read first.
  """

  @max_depth 3
  @max_rows 30
  @max_items 10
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
  @first ~w(command cmd message url query pattern file_path notebook_path path description
            prompt subagent_type)

  @doc """
  The tool as a person reads it and what it is for: `%{tool: "git", via:
  "server", title?: false, rows: [...]}`. `via` is the MCP server of an MCP
  tool. `title?` is true when `tool_name` is a sentence (Copilot's
  notification title, "Path permission needed") and not a tool's name.
  """
  def build(tool_name, input) do
    {tool, via} = names(tool_name)
    input = normalise(input)

    %{
      tool: tool,
      via: via,
      title?: is_binary(tool_name) and String.contains?(String.trim(tool_name), " "),
      rows: rows(tool_name, input) |> cap()
    }
  end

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

  @doc "The request as plain lines, for a log: a label and its value on each."
  def text(tool_name, input) do
    %{tool: tool, rows: rows} = build(tool_name, input)

    body =
      Enum.map(rows, fn
        {:diff, label, lines} -> "#{label}:\n" <> Enum.map_join(lines, "\n", &diff_line/1)
        {:list, label, items} -> "#{label}: " <> Enum.join(items, ", ")
        {_kind, label, value} -> "#{label}: #{value}"
      end)

    Enum.join([tool | body], "\n")
  end

  defp diff_line({:ins, text}), do: "+ " <> text
  defp diff_line({:del, text}), do: "- " <> text
  defp diff_line({:eq, text}), do: "  " <> text
  defp diff_line({:gap, text}), do: text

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

  defp cap(rows) do
    if length(rows) > @max_rows do
      Enum.take(rows, @max_rows) ++
        [{:text, "More", "#{length(rows) - @max_rows} more fields not shown"}]
    else
      rows
    end
  end

  # ---- known tools ---------------------------------------------------

  defp rows(name, input) when name in @shell_tools, do: shell(input)
  defp rows(name, input) when name in @patch_tools, do: patch(input)

  defp rows("Edit", %{"old_string" => old, "new_string" => new} = input)
       when is_binary(old) and is_binary(new) do
    path(input, "file_path") ++
      [diff("Change", old, new)] ++ generic(Map.drop(input, ~w(file_path old_string new_string)))
  end

  defp rows("MultiEdit", %{"edits" => edits} = input) when is_list(edits) do
    changes =
      edits
      |> Enum.with_index(1)
      |> Enum.flat_map(fn
        {%{"old_string" => old, "new_string" => new}, n} when is_binary(old) and is_binary(new) ->
          [diff("Change #{n}", old, new)]

        {other, n} ->
          generic(%{"Change #{n}" => other})
      end)

    path(input, "file_path") ++ changes ++ generic(Map.drop(input, ~w(file_path edits)))
  end

  defp rows("TodoWrite", %{"todos" => todos} = input) when is_list(todos) do
    items =
      Enum.map(todos, fn
        %{"content" => content} = todo -> "#{todo_mark(todo["status"])} #{content}"
        other -> other |> scalar() || "?"
      end)

    [{:list, "Tasks", items}] ++ generic(Map.delete(input, "todos"))
  end

  defp rows(_name, input), do: generic(input)

  defp todo_mark("completed"), do: "[x]"
  defp todo_mark("in_progress"), do: "[~]"
  defp todo_mark(_status), do: "[ ]"

  defp path(input, key) do
    case input[key] do
      path when is_binary(path) and path != "" -> [{:path, "File", path}]
      _ -> []
    end
  end

  defp shell(input) do
    command = command_text(input["command"] || input["cmd"])
    rest = Map.drop(input, ~w(command cmd description timeout run_in_background))

    List.flatten([
      if(command, do: [{:code, "Command", command}], else: []),
      text_row("Description", input["description"]),
      timeout(input["timeout"]),
      flag("Runs in the background", input["run_in_background"]),
      generic(rest)
    ])
  end

  # A Codex command is a list of arguments, often `["bash", "-lc", script]`.
  defp command_text(command) when is_binary(command), do: nonblank(command)

  defp command_text([shell, flag, script])
       when is_binary(script) and flag in ["-c", "-lc", "-ic", "-lic"] and is_binary(shell),
       do: nonblank(script)

  defp command_text(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: list |> Enum.map_join(" ", &quote_arg/1) |> nonblank()
  end

  defp command_text(_other), do: nil

  defp quote_arg(arg) do
    if arg != "" and Regex.match?(~r/\A[\w@%+=:,.\/-]+\z/, arg),
      do: arg,
      else: "'" <> String.replace(arg, "'", "'\\''") <> "'"
  end

  # Claude Code's timeout is in milliseconds.
  defp timeout(ms) when is_integer(ms) and ms >= 1000 do
    [{:meta, "Timeout", seconds(div(ms, 1000))}]
  end

  defp timeout(ms) when is_integer(ms), do: [{:meta, "Timeout", "#{ms} ms"}]
  defp timeout(_other), do: []

  defp seconds(s) when s >= 3600 and rem(s, 3600) == 0, do: "#{div(s, 3600)} h"
  defp seconds(s) when s >= 60 and rem(s, 60) == 0, do: "#{div(s, 60)} min"
  defp seconds(s), do: "#{s} s"

  defp flag(label, true), do: [{:meta, label, "yes"}]
  defp flag(_label, _other), do: []

  defp patch(input) do
    text =
      Enum.find_value(["input", "patch", "command", "diff"], fn key ->
        case input[key] do
          text when is_binary(text) and text != "" -> text
          [_ | _] = list -> command_text(list)
          _ -> nil
        end
      end)

    if text,
      do: [{:patch, "Patch", text}] ++ generic(Map.drop(input, ~w(input patch command diff))),
      else: generic(input)
  end

  # ---- anything else -------------------------------------------------

  defp generic(input) when input == %{}, do: []

  defp generic(input) do
    input
    |> Enum.sort_by(fn {key, _value} -> {first_rank(key), key} end)
    |> Enum.flat_map(fn {key, value} -> value_rows(label(key), key, value, 0) end)
  end

  defp first_rank(key) do
    case Enum.find_index(@first, &(&1 == key)) do
      nil -> length(@first)
      index -> index
    end
  end

  defp label(key) do
    key
    |> to_string()
    |> String.replace(["_", "-"], " ")
    |> String.trim()
    |> case do
      "" -> "Value"
      text -> String.upcase(String.first(text)) <> String.slice(text, 1..-1//1)
    end
  end

  defp value_rows(_label, _key, nil, _depth), do: []

  defp value_rows(label, _key, bool, _depth) when is_boolean(bool),
    do: [{:meta, label, if(bool, do: "yes", else: "no")}]

  defp value_rows(label, _key, number, _depth) when is_number(number),
    do: [{:meta, label, to_string(number)}]

  # A command, a file's content or other code is shown as written, even
  # when it is valid JSON such as `[1,2]`.
  defp value_rows(label, key, value, _depth) when is_binary(value) and key in @code_keys,
    do: string_row(label, key, value)

  defp value_rows(label, key, value, depth) when is_binary(value) do
    case decode(value) do
      decoded when is_map(decoded) or is_list(decoded) -> value_rows(label, key, decoded, depth)
      _plain -> string_row(label, key, value)
    end
  end

  defp value_rows(label, _key, [], _depth), do: [{:text, label, "none"}]

  defp value_rows(label, key, list, depth) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) or is_number(&1) or is_boolean(&1))) do
      items = Enum.map(list, &to_string/1)
      shown = Enum.take(items, @max_items)
      more = length(items) - length(shown)
      [{:list, label, shown ++ more_note(more)}]
    else
      list
      |> Enum.take(@max_items)
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {item, n} ->
        value_rows("#{label} #{n}", "#{key}.#{n}", item, depth + 1)
      end)
    end
  end

  defp value_rows(label, _key, %{} = map, depth) when depth < @max_depth do
    map
    |> stringify()
    |> Enum.sort_by(fn {key, _value} -> {first_rank(key), key} end)
    |> Enum.flat_map(fn {key, value} ->
      value_rows("#{label} › #{String.downcase(label(key))}", key, value, depth + 1)
    end)
  end

  # Only what lies deeper than a person will read as fields.
  defp value_rows(label, _key, deep, _depth),
    do: [{:code, label, Jason.encode!(deep, pretty: true)}]

  defp more_note(n) when n > 0, do: ["… and #{n} more"]
  defp more_note(_n), do: []

  defp string_row(label, key, value) do
    value = String.trim_trailing(value)

    cond do
      value == "" -> []
      key in @path_keys and not String.contains?(value, "\n") -> [{:path, label, value}]
      url?(value) -> [{:link, label, value}]
      key in @code_keys or String.contains?(value, "\n") -> [{code_kind(value), label, value}]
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

  defp text_row(label, value) when is_binary(value) do
    case nonblank(value) do
      nil -> []
      text -> [{:text, label, text}]
    end
  end

  defp text_row(_label, _value), do: []

  defp nonblank(text) do
    if String.trim(text) == "", do: nil, else: String.trim_trailing(text)
  end

  defp scalar(value) when is_binary(value) or is_number(value) or is_boolean(value),
    do: to_string(value)

  defp scalar(_other), do: nil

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

  # A long run of unchanged lines keeps its ends and says how many it hides.
  defp trim_equal(items) when length(items) > 2 * @context + 2 do
    hidden = length(items) - 2 * @context

    Enum.map(Enum.take(items, @context), &{:eq, &1}) ++
      [{:gap, "… #{hidden} unchanged lines"}] ++
      Enum.map(Enum.take(items, -@context), &{:eq, &1})
  end

  defp trim_equal(items), do: Enum.map(items, &{:eq, &1})
end
