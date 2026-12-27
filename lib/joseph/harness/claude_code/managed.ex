defmodule Joseph.Harness.ClaudeCode.Managed do
  @moduledoc """
  What the machine's managed settings mean for the gate on connectors.

  Claude Code reads managed settings from `/etc/claude-code`
  (`managed-settings.json`, then the files of `managed-settings.d` in the
  order of their names), and they come before the settings a task is
  launched with. Two of them, `allowManagedHooksOnly` and
  `disableAllHooks`, switch the gate off, so no task is launched while one
  of them is set and the policy has connectors.

  Managed settings also decide whether Claude Code loads its own guard,
  `sec-default@builtin`, which holds its mods (plugins that hook into
  Claude Code itself) to what a hook such as the gate has refused. Without
  it a task is launched all the same, with a warning in the server's log.
  The NixOS option `services.joseph.claude.guardRefusals` writes a file
  that loads it.

  Managed settings can also come from an organisation's server or from
  device management, which this does not see. The folder is
  `config :joseph, Joseph.Harness.ClaudeCode, managed_dir:`.
  """

  require Logger

  @dir "/etc/claude-code"
  @guard "sec-default@builtin"

  @doc """
  Whether a task whose policy has connectors may be launched: `:ok`, or
  `{:error, {:gate_off, problems}}`.
  """
  def check(dir \\ dir()) do
    with {:ok, settings} <- read(dir) do
      off =
        for key <- ~w(allowManagedHooksOnly disableAllHooks), last(settings, key) == true, do: key

      cond do
        off != [] ->
          {:error,
           {:gate_off,
            for(key <- off, do: "#{key} in #{dir} switches off the hook that asks the user first")}}

        not guarded?(dir, settings) ->
          Logger.warning(
            "The policy has connectors, and Claude Code's managed settings on this machine do " <>
              "not load its guard for mods. See services.joseph.claude.guardRefusals."
          )

          :ok

        true ->
          :ok
      end
    end
  end

  defp dir do
    :joseph
    |> Application.get_env(Joseph.Harness.ClaudeCode, [])
    |> Keyword.get(:managed_dir, @dir)
  end

  # Every file's settings, in the order Claude Code reads them.
  defp read(dir) do
    files =
      [Path.join(dir, "managed-settings.json")] ++
        Enum.sort(Path.wildcard(Path.join(dir, "managed-settings.d/*.json")))

    Enum.reduce_while(files, {:ok, []}, fn file, {:ok, settings} ->
      with {:ok, text} <- File.read(file),
           {:ok, %{} = data} <- Jason.decode(text) do
        {:cont, {:ok, settings ++ [data]}}
      else
        {:error, :enoent} -> {:cont, {:ok, settings}}
        _ -> {:halt, {:error, {:gate_off, ["#{file} cannot be read"]}}}
      end
    end)
  end

  defp last(settings, key) do
    settings |> Enum.filter(&is_map_key(&1, key)) |> List.last(%{}) |> Map.get(key)
  end

  # A list of mods to load first that leaves the guard out takes it away.
  defp guarded?(dir, settings) do
    case for(%{"prependPlugins" => list} when is_list(list) <- settings, do: list) do
      [] -> settings != [] or File.exists?(Path.join(dir, "managed-mcp.json"))
      lists -> Enum.any?(lists, &(@guard in &1))
    end
  end
end
