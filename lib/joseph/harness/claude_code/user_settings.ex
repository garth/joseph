defmodule Joseph.Harness.ClaudeCode.UserSettings do
  @moduledoc """
  What a sandboxed Claude Code task is given of the user's own
  `settings.json`: the rules that hold an agent back and the attribution
  setting, and nothing else.

  The file itself stays outside the sandbox, because it can hold keys, in
  its `env` and in the commands of its hooks. `read/0` takes these from it,
  for the settings file the server passes at each start:

    * `permissions.deny` and `permissions.ask`;
    * `autoMode`, with `environment`, `allow`, `soft_deny`, `hard_deny` and
      `classifyAllShell`. A list there without `"$defaults"` takes the
      place of Claude Code's own, so the lists go together: one left out
      could leave the task with looser rules than the user has;
    * `attribution`, with `commit`, `pr` and `sessionUrl`, and the older
      `includeCoAuthoredBy`.

  Any other key stays out, one inside `permissions`, `autoMode` or
  `attribution` included, so a key that a later Claude Code adds is not
  carried until it is added here.

  With no file, or an empty one, there is nothing to carry. A file that is
  there and cannot be read, or that has one of these keys in a shape
  Claude Code does not take, is an error: the task would otherwise run
  without rules the user believes it has. Nothing of the file's text goes
  into the error or the log.
  """

  require Logger

  @auto_mode_lists ~w(environment allow soft_deny hard_deny)

  # A rule for one of these tools whose path begins with a single slash is
  # about the folder of the settings file it stands in.
  @anchored ~r/\A((?:Read|Edit|Write|MultiEdit|NotebookEdit|Glob|Grep|Cd)\()(\/(?!\/).*\))\z/s

  @doc """
  The settings to carry into the sandbox, as a map with the names Claude
  Code uses, or `{:error, :claude_settings}`.
  """
  def read do
    file = Path.join(folder(), "settings.json")

    with {:ok, text} <- text(file),
         {:ok, settings} <- decode(text),
         {:ok, carried} <- carried(settings) do
      {:ok, carried}
    else
      {:error, problem} ->
        Logger.error(
          "Claude Code's settings.json could not be used for a sandboxed task: #{problem}"
        )

        {:error, :claude_settings}
    end
  end

  # Where Claude Code reads the user's settings outside the sandbox.
  defp folder do
    case System.get_env("CLAUDE_CONFIG_DIR") do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> Path.join(Joseph.Sandbox.user_home(), ".claude")
    end
  end

  # Only a name that is not there at all is no file. A link that leads
  # nowhere is a file that cannot be read.
  defp text(file) do
    case File.lstat(file) do
      {:error, :enoent} ->
        {:ok, ""}

      _ ->
        with {:ok, %File.Stat{type: :regular}} <- File.stat(file),
             {:ok, text} <- File.read(file) do
          {:ok, text}
        else
          _ -> {:error, "it cannot be read"}
        end
    end
  end

  defp decode(text) do
    if String.valid?(text) and String.trim(text) == "" do
      {:ok, %{}}
    else
      case Jason.decode(text) do
        {:ok, %{} = settings} -> {:ok, settings}
        _ -> {:error, "it is not a JSON object"}
      end
    end
  end

  defp carried(settings) do
    with {:ok, permissions} <- part(settings, "permissions", &permission/2),
         {:ok, auto_mode} <- part(settings, "autoMode", &auto_mode/2),
         {:ok, attribution} <- attribution(settings),
         {:ok, older} <- pick(settings, "", &older/2) do
      {:ok, permissions |> Map.merge(auto_mode) |> Map.merge(attribution) |> Map.merge(older)}
    end
  end

  defp part(settings, name, check) do
    case settings do
      %{^name => %{} = map} ->
        with {:ok, kept} <- pick(map, name <> ".", check),
             do: {:ok, if(kept == %{}, do: %{}, else: %{name => kept})}

      %{^name => _other} ->
        {:error, "#{name} is not an object"}

      _ ->
        {:ok, %{}}
    end
  end

  # `check` gives what to keep of a key, `:skip` for one that is not on the
  # list, or `:error` for a value of the wrong kind.
  defp pick(map, prefix, check) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, kept} ->
      case check.(key, value) do
        {:ok, value} -> {:cont, {:ok, Map.put(kept, key, value)}}
        :skip -> {:cont, {:ok, kept}}
        :error -> {:halt, {:error, "#{prefix}#{key} is not of the right kind"}}
      end
    end)
  end

  defp permission(key, rules) when key in ~w(deny ask) do
    with {:ok, rules} <- strings(rules), do: {:ok, Enum.map(rules, &anchor/1)}
  end

  defp permission(_key, _value), do: :skip

  defp auto_mode(key, rules) when key in @auto_mode_lists, do: strings(rules)
  defp auto_mode("classifyAllShell", value), do: boolean(value)
  defp auto_mode(_key, _value), do: :skip

  # `false` leaves every attribution out.
  defp attribution(%{"attribution" => false}), do: {:ok, %{"attribution" => false}}
  defp attribution(settings), do: part(settings, "attribution", &attribution/2)

  defp attribution(key, text) when key in ~w(commit pr),
    do: if(is_binary(text), do: {:ok, text}, else: :error)

  defp attribution("sessionUrl", value), do: boolean(value)
  defp attribution(_key, _value), do: :skip

  defp older("includeCoAuthoredBy", value), do: boolean(value)
  defp older(_key, _value), do: :skip

  defp strings(list) do
    if is_list(list) and Enum.all?(list, &is_binary/1), do: {:ok, list}, else: :error
  end

  defp boolean(value), do: if(is_boolean(value), do: {:ok, value}, else: :error)

  # `Read(/notes/**)` in the user's file is about `notes` beside that file.
  # In the file the server passes it would be about the launch folder, so
  # it is written out from the root, which two slashes stand for.
  defp anchor(rule), do: Regex.replace(@anchored, rule, "\\1/#{escaped(folder())}\\2")

  defp escaped(folder), do: String.replace(folder, "\\", "\\\\")
end
