defmodule Joseph.Policy do
  @moduledoc """
  The delegation policy: the YAML front matter of Joseph's
  AGENTS.md, which the server enforces, and the markdown body, which goes
  to Joseph as guidance.

  The file is `AGENTS.md` in the config location (`Joseph.Paths.get(:config)`).
  It is read each time it is needed, so an edit takes effect on the next
  task. Without a file, the starter template that ships with Joseph
  applies. A file that cannot be read as a policy is an error, and no task
  starts until it is fixed.

  Enforced so far:

    * `delegation.default_harness`
    * `delegation.default_model` and `delegation.default_effort`: what a
      task in the default harness is launched with when the request names
      neither. Left out, or `default`, the harness chooses.
    * `coordinator.harness`, `coordinator.model` and `coordinator.effort`:
      the same for Joseph's own session. The harness defaults to
      `delegation.default_harness`.
    * `delegation.reuse`: `new`, `per-workspace` or `per-topic`. Reuse by
      topic is not built (the topics of `Joseph.Topics` file messages and
      decide nothing here), so `per-topic` is enforced as `per-workspace`
      and the rest is left to Joseph.
    * `delegation.when_busy`: `queue`, `new-session` or `ask`
    * `delegation.max_concurrent`: how many tasks may be in a turn at
      once. `0` means no limit.
    * `workspaces.default`: `scratch` or `none`, the two types that need
      nothing else said
    * `workspaces.scratch_ttl`
    * `workspaces.repo_finish`: how a task in a `repo` workspace has to
      end. `pull-request` (the default) and `push` put the rule in the
      worker's instructions and make `complete_task` refuse while the
      worktree holds work that is not committed and pushed.
      `pull-request` also asks a task on a branch of its own for a pull
      request. `none` gives no rule and refuses nothing; work left in the
      worktree is still named in the report.
    * `workspaces.git_mode`: the git mode of a repository that names none
      in the server's configuration: `branch`, `direct` or `mixed` (the
      default). See `Joseph.Workspaces`.
    * `limits`: the limits on messages between linked tasks
      (`Joseph.Messages`), each a whole number or, for a time, a duration
      such as `4h`. `0` turns one off. `peers_per_task` (4),
      `chain_hops` (12), `chain_messages_per_hour` (60),
      `identical_messages` (3), `chain_wall_time` (4h),
      `task_messages_per_day` (200), `task_wall_time` (8h),
      `peer_reply_wait` (30m) and `chain_join_window` (30m).
    * `links.across_repositories`: whether Joseph may link two tasks on
      different repositories. Off unless it is `true`.
    * `connectors`: the MCP servers whose tools change something outside
      this machine, such as a ticket system or a time tracker. Each entry
      has `server`, the server's name as it stands in its tools' names
      (`mcp__<server>__<tool>`), `label`, what the person calls it, and
      `read`, the tools that only read. A Claude Code task asks the
      person before it calls any other tool of that server, one the list
      has never heard of included (`connector/2`). `source`, where Claude
      Code has the server from, is needed only when it is not the usual one.

  A model or effort its harness does not take makes the file invalid, so a
  slip is found when the file is read and not when a task is launched.

  Other keys are accepted and ignored.
  """

  alias Joseph.Harness
  alias Joseph.Paths
  alias Joseph.Sessions.Session

  @reuse ~w(new per-workspace per-topic)
  @when_busy ~w(queue new-session ask)
  @repo_finish ~w(pull-request push none)
  @git_modes ~w(branch direct mixed)

  defstruct default_harness: "claude-code",
            default_model: nil,
            default_effort: nil,
            coordinator_harness: nil,
            coordinator_model: nil,
            coordinator_effort: nil,
            # The model and effort chosen in the web app for tasks in each
            # harness, by its name (`Joseph.Preferences.apply_to/1`).
            harness_defaults: %{},
            reuse: "per-workspace",
            when_busy: "queue",
            max_concurrent: 4,
            default_workspace: "scratch",
            scratch_ttl: 7 * 24 * 60 * 60,
            repo_finish: "pull-request",
            git_mode: "mixed",
            limits: %{},
            across_repositories: false,
            # Each `%{server: name, label: text, read: [tool]}`.
            connectors: [],
            connectors_given?: false,
            body: "",
            version: nil

  @type t :: %__MODULE__{}

  # The limits on messages (`Joseph.Messages`): each one's name under
  # `limits:`, whether it is a count or a time, and its default.
  @limits [
    peers_per_task: {:count, 4},
    chain_hops: {:count, 12},
    chain_messages_per_hour: {:count, 60},
    identical_messages: {:count, 3},
    chain_wall_time: {:duration, 4 * 60 * 60},
    task_messages_per_day: {:count, 200},
    task_wall_time: {:duration, 8 * 60 * 60},
    peer_reply_wait: {:duration, 30 * 60},
    chain_join_window: {:duration, 30 * 60}
  ]

  @doc "The default limits on messages, by name, with times in seconds."
  def default_limits, do: Map.new(@limits, fn {name, {_kind, default}} -> {name, default} end)

  @doc "The limit `name` of `policy`, the default where the policy has none."
  def limit(%__MODULE__{limits: limits}, name), do: Map.get(limits, name, default_limits()[name])

  def path, do: Path.join(Paths.get(:config), "AGENTS.md")

  @doc "Reads the policy. Returns `{:ok, policy}` or `{:error, {:invalid_policy, problems}}`."
  def load do
    case File.read(path()) do
      {:ok, text} ->
        parse(text)

      {:error, :enoent} ->
        parse(File.read!(template()))

      {:error, reason} ->
        {:error, {:invalid_policy, ["#{path()}: #{:file.format_error(reason)}"]}}
    end
  end

  @doc "The starter AGENTS.md that ships with Joseph."
  def template, do: Application.app_dir(:joseph, "priv/templates/AGENTS.md")

  @doc "Reads a policy from the text of an AGENTS.md."
  def parse(text) when is_binary(text) do
    with {:ok, yaml, body} <- split(text),
         {:ok, data} <- read_yaml(yaml) do
      delegation = section(data, "delegation")
      workspaces = section(data, "workspaces")
      coordinator = section(data, "coordinator")
      limits = section(data, "limits")
      links = section(data, "links")
      defaults = %__MODULE__{}

      default_harness = string(delegation, "delegation.default_harness", defaults.default_harness)

      fields = [
        default_harness: default_harness,
        default_model: setting(delegation, "delegation.default_model"),
        default_effort: setting(delegation, "delegation.default_effort"),
        coordinator_harness: string(coordinator, "coordinator.harness", elem(default_harness, 1)),
        coordinator_model: setting(coordinator, "coordinator.model"),
        coordinator_effort: setting(coordinator, "coordinator.effort"),
        reuse: one_of(delegation, "delegation.reuse", @reuse, defaults.reuse),
        when_busy: one_of(delegation, "delegation.when_busy", @when_busy, defaults.when_busy),
        max_concurrent: count(delegation, "delegation.max_concurrent", defaults.max_concurrent),
        default_workspace:
          one_of(workspaces, "workspaces.default", ~w(scratch none), defaults.default_workspace),
        scratch_ttl: duration(workspaces, "workspaces.scratch_ttl", defaults.scratch_ttl),
        repo_finish:
          one_of(workspaces, "workspaces.repo_finish", @repo_finish, defaults.repo_finish),
        git_mode: one_of(workspaces, "workspaces.git_mode", @git_modes, defaults.git_mode),
        limits: limits(limits),
        across_repositories:
          one_of(links, "links.across_repositories", [true, false], defaults.across_repositories),
        connectors: connectors(data["connectors"]),
        # `connectors: []` says that there are none. A file that leaves the
        # key out, or that lost its front matter, says nothing about them.
        connectors_given?: {:ok, is_list(data["connectors"])}
      ]

      case for {_field, {:error, problem}} <- fields, do: problem do
        [] ->
          values = for {field, {:ok, value}} <- fields, do: {field, value}
          policy = struct(%__MODULE__{body: String.trim(body), version: version(text)}, values)

          case unsupported(policy) do
            [] -> {:ok, policy}
            problems -> {:error, {:invalid_policy, problems}}
          end

        problems ->
          {:error, {:invalid_policy, problems}}
      end
    end
  end

  @doc """
  Decides what a request for a task does, given `occupant`: the session
  that already holds the workspace the task asks for, or `nil`.

  Returns `{action, rule}`, where `rule` names the setting that decided
  and `action` is one of:

    * `:new`: a new session, started as soon as the limits allow
    * `:behind`: a new session that waits until the occupant has finished
    * `:join`: the request goes into the occupant's queue
    * `:ask`: nothing happens, and Joseph is told to ask the user
  """
  def decide(%__MODULE__{}, nil), do: {:new, "workspace is free"}

  def decide(%__MODULE__{reuse: "new"}, %Session{}), do: {:behind, "delegation.reuse=new"}

  def decide(%__MODULE__{reuse: reuse, when_busy: when_busy}, %Session{status: status}) do
    cond do
      status not in ["queued", "starting", "running"] -> {:join, "delegation.reuse=#{reuse}"}
      when_busy == "queue" -> {:join, "delegation.when_busy=queue"}
      when_busy == "new-session" -> {:behind, "delegation.when_busy=new-session"}
      when_busy == "ask" -> {:ask, "delegation.when_busy=ask"}
    end
  end

  @doc "Whether another task may start a turn when `running` already are in one."
  def room?(%__MODULE__{max_concurrent: 0}, _running), do: true
  def room?(%__MODULE__{max_concurrent: max}, running), do: running < max

  @doc """
  How a task in a `repo` workspace has to end: `"pull-request"`, `"push"`
  or `"none"`. A policy that cannot be read counts as the default, so a
  slip in AGENTS.md does not switch the safeguard off.
  """
  def repo_finish do
    case load() do
      {:ok, %__MODULE__{repo_finish: repo_finish}} -> repo_finish
      _ -> %__MODULE__{}.repo_finish
    end
  end

  @doc """
  The git mode of a repository that names none: `"branch"`, `"direct"` or
  `"mixed"`. A policy that cannot be read counts as `"branch"`, the one
  mode that keeps every task off the default branch, so a slip in
  AGENTS.md does not open it.
  """
  def git_mode do
    case load() do
      {:ok, %__MODULE__{git_mode: git_mode}} -> git_mode
      _ -> "branch"
    end
  end

  @doc """
  What the policy says of the tool `name`, as a harness names it
  (`mcp__<server>__<tool>`), called on the MCP server `origin`:

    * `{:read, connector}` for a tool on a connector's `read` list
    * `{:change, connector}` for any other tool of a connector
    * `{:unsure, connector}` for a tool whose name begins like a
      connector's while `origin` is another server, or is not known
    * `nil` for a tool of no connector

  `origin` is what Claude Code says of the server, a map with its
  `"name"` and `"source"`. A tool's name alone does not tell which server
  has it: `a__b` in it may be the server `a__b` or the tool `b__…` of the
  server `a`, and a server of the same name can come from the task's own
  repository. A policy that cannot be read gives `nil`, and the caller then
  asks as it does for any tool.
  """
  def connector(name, origin) when is_binary(name) do
    with {:ok, %__MODULE__{connectors: connectors}} <- load(),
         %{} = connector <- Enum.find(connectors, &String.starts_with?(name, prefix(&1))) do
      tool = String.replace_prefix(name, prefix(connector), "")

      cond do
        not from?(connector, origin) -> {:unsure, connector}
        tool in connector.read -> {:read, connector}
        true -> {:change, connector}
      end
    else
      _ -> nil
    end
  end

  def connector(_name, _origin), do: nil

  defp prefix(%{server: server}), do: "mcp__#{server}__"

  defp from?(connector, %{"name" => name, "source" => source})
       when is_binary(name) and is_binary(source),
       do: plain(name) == plain(connector.server) and source in connector.sources

  defp from?(_connector, _origin), do: false

  # A server's name as a tool's name has it, with every other character
  # turned to `_`. Claude Code does not say how it treats a run of them, so
  # a run counts as one.
  defp plain(name) do
    name |> String.replace(~r/[^A-Za-z0-9-]+/, "_") |> String.trim("_")
  end

  defp connectors(nil), do: {:ok, []}

  defp connectors(entries) when is_list(entries) do
    entries = Enum.map(entries, &connector_entry/1)

    case Enum.filter(entries, &is_binary/1) do
      [] -> distinct(entries)
      problems -> {:error, Enum.join(problems, "; ")}
    end
  end

  defp connectors(other), do: {:error, "connectors must be a list, not #{inspect(other)}"}

  # Two entries that could both be meant by one tool, or that a person
  # could not tell apart on a request, are an error.
  defp distinct(entries) do
    pairs = for {a, i} <- Enum.with_index(entries), b <- Enum.drop(entries, i + 1), do: {a, b}

    problem =
      Enum.find_value(pairs, fn {a, b} ->
        cond do
          plain(a.server) == plain(b.server) ->
            "connectors: #{a.server} and #{b.server} are the same server"

          String.starts_with?(prefix(a), prefix(b)) or String.starts_with?(prefix(b), prefix(a)) ->
            "connectors: a tool's name cannot tell #{a.server} from #{b.server}"

          same_label?(a.label, b.label) ->
            "connectors: #{a.server} and #{b.server} have the same label"

          true ->
            nil
        end
      end)

    if problem, do: {:error, problem}, else: {:ok, entries}
  end

  defp same_label?(a, b),
    do: String.downcase(String.trim(a)) == String.downcase(String.trim(b))

  # Where Claude Code has a server from. A connector of the person's
  # claude.ai account is `claudeai`. Any other is one that they set up
  # themselves, and not one that a repository (`project`) or a plugin brings.
  defp sources("claude_ai_" <> _), do: ["claudeai"]
  defp sources(_server), do: ~w(user local managed enterprise)

  # The name is checked against what a harness makes of a server's name,
  # so that an entry that could never match is found when the file is read.
  defp connector_entry(%{"server" => server} = entry) when is_binary(server) do
    label = Map.get(entry, "label", server)
    read = Map.get(entry, "read") || []
    source = Map.get(entry, "source")

    cond do
      not String.match?(server, ~r/\A[A-Za-z0-9_-]+\z/) ->
        "connectors: server must be the name in its tools' names, " <>
          "letters, digits, _ and - only, not #{inspect(server)}"

      not (is_binary(label) and String.trim(label) != "") ->
        "connectors: the label of #{server} must be a string, not #{inspect(label)}"

      not (is_list(read) and Enum.all?(read, &is_binary/1)) ->
        "connectors: read of #{server} must be a list of tool names, not #{inspect(read)}"

      not (is_nil(source) or (is_binary(source) and source != "")) ->
        "connectors: source of #{server} must be a string, not #{inspect(source)}"

      true ->
        sources = if source, do: [source], else: sources(server)
        %{server: server, label: label, read: read, sources: sources}
    end
  end

  defp connector_entry(other),
    do: "connectors: each entry needs a server, not #{inspect(other)}"

  defp split(text) do
    case Regex.run(~r/\A---[ \t]*\r?\n(.*?)\r?\n---[ \t]*(?:\r?\n(.*))?\z/s, text) do
      [_, yaml] -> {:ok, yaml, ""}
      [_, yaml, body] -> {:ok, yaml, body}
      nil -> {:ok, "", text}
    end
  end

  defp read_yaml(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, %{} = data} ->
        {:ok, data}

      {:ok, nil} ->
        {:ok, %{}}

      {:ok, _other} ->
        {:error, {:invalid_policy, ["the front matter must be a mapping"]}}

      {:error, error} ->
        {:error, {:invalid_policy, ["front matter: " <> Exception.message(error)]}}
    end
  end

  defp section(data, key) do
    case data[key] do
      %{} = section -> section
      _ -> %{}
    end
  end

  defp key(name), do: name |> String.split(".") |> List.last()

  defp string(section, name, default) do
    case Map.get(section, key(name), default) do
      value when is_binary(value) and value != "" -> {:ok, value}
      other -> {:error, "#{name} must be a string, not #{inspect(other)}"}
    end
  end

  # A model or effort: a string, or nothing for the harness's own choice.
  defp setting(section, name) do
    case Map.get(section, key(name)) do
      nil -> {:ok, nil}
      value when is_binary(value) -> {:ok, Harness.setting(value)}
      other -> {:error, "#{name} must be a string, not #{inspect(other)}"}
    end
  end

  # The models and efforts the policy names that their harness does not
  # take. A harness that is not configured is reported when it is asked
  # for, as it was before these settings existed.
  defp unsupported(%__MODULE__{} = policy) do
    for {where, harness, model, effort} <- [
          {"delegation.default_model and default_effort", policy.default_harness,
           policy.default_model, policy.default_effort},
          {"coordinator.model and effort", policy.coordinator_harness, policy.coordinator_model,
           policy.coordinator_effort}
        ],
        {:error, {:unsupported, _, _, _, _} = refusal} <- [Harness.check(harness, model, effort)],
        do: "#{where}: #{Harness.refusal(refusal)}"
  end

  defp one_of(section, name, allowed, default) do
    value = Map.get(section, key(name), default)

    if value in allowed,
      do: {:ok, value},
      else: {:error, "#{name} must be one of #{Enum.join(allowed, ", ")}, not #{inspect(value)}"}
  end

  defp limits(section) do
    fields =
      for {name, {kind, default}} <- @limits do
        key = "limits.#{name}"

        {name,
         if(kind == :count,
           do: count(section, key, default),
           else: duration(section, key, default)
         )}
      end

    case for {_name, {:error, problem}} <- fields, do: problem do
      [] -> {:ok, Map.new(fields, fn {name, {:ok, value}} -> {name, value} end)}
      problems -> {:error, Enum.join(problems, "; ")}
    end
  end

  defp count(section, name, default) do
    case Map.get(section, key(name), default) do
      value when is_integer(value) and value >= 0 -> {:ok, value}
      other -> {:error, "#{name} must be a whole number of 0 or more, not #{inspect(other)}"}
    end
  end

  @units %{"s" => 1, "m" => 60, "h" => 3600, "d" => 86_400}

  defp duration(section, name, default) do
    value = Map.get(section, key(name), default)

    with false <- is_integer(value) and value >= 0,
         true <- is_binary(value),
         [_, number, unit] <- Regex.run(~r/\A(\d+)([smhd])\z/, value) do
      {:ok, String.to_integer(number) * @units[unit]}
    else
      true -> {:ok, value}
      _ -> {:error, "#{name} must be a time such as 7d, 12h or 30m, not #{inspect(value)}"}
    end
  end

  defp version(text) do
    :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower) |> String.slice(0, 12)
  end
end
